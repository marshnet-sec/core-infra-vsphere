#!/usr/bin/env python3
"""
Dynamic Ansible inventory for the consolidated infra monorepo.

Reads all per-stack Terraform JSON output files from:
    <repo_root>/outputs/terraform/<stack>.json

Each file is produced by:
    terraform -chdir=terraform/stacks/<stack> output -json ansible_inventory > outputs/terraform/<stack>.json

Hosts are grouped by:
    - stack_<name>         e.g. stack_dev, stack_gitlab
    - env_<name>           e.g. env_production
    - app_<name>           from the Application tag
    - component_<name>     from the Component tag
    - vsphere_vms          all vSphere VMs

Supports:
    ANSIBLE_STACK=<name>   Filter output to a single stack's hosts
    ANSIBLE_INVENTORY_DEBUG=true  Enable debug logging to stderr

Usage (called by Ansible automatically):
    ansible_inventory.py --list
    ansible_inventory.py --host <hostname>
"""

import json
import os
import sys
import glob
import argparse
from typing import Dict, Any, List


class ConsolidatedInventory:
    """Multi-stack dynamic Ansible inventory from Terraform outputs."""

    def __init__(self):
        self.inventory: Dict[str, Any] = {
            '_meta': {'hostvars': {}},
            'all': {'children': []},
        }
        # Repo root: two levels up from this script (ansible/inventory/ → repo root)
        self.script_dir = os.path.dirname(os.path.abspath(__file__))
        self.repo_root = os.path.normpath(os.path.join(self.script_dir, '..', '..'))
        self.tf_output_dir = os.path.join(self.repo_root, 'outputs', 'terraform')
        self.debug = os.environ.get('ANSIBLE_INVENTORY_DEBUG', 'false').lower() == 'true'
        self.filter_stack = os.environ.get('ANSIBLE_STACK', '').strip()

    def log(self, message: str) -> None:
        if self.debug:
            print(f'DEBUG: {message}', file=sys.stderr)

    def sanitize(self, name: str) -> str:
        """Return an Ansible-compatible group name."""
        return name.lower().replace('-', '_').replace(' ', '_').replace('.', '_')

    def add_group(self, group_name: str) -> None:
        group_name = self.sanitize(group_name)
        if group_name not in self.inventory:
            self.inventory[group_name] = {'hosts': []}
        if group_name not in self.inventory['all']['children']:
            self.inventory['all']['children'].append(group_name)

    def add_host_to_group(self, group_name: str, hostname: str) -> None:
        self.add_group(group_name)
        group_name = self.sanitize(group_name)
        if hostname not in self.inventory[group_name]['hosts']:
            self.inventory[group_name]['hosts'].append(hostname)

    def discover_stack_files(self) -> List[tuple]:
        """Return list of (stack_name, file_path) tuples for available JSON outputs."""
        if not os.path.isdir(self.tf_output_dir):
            self.log(f'Terraform output directory not found: {self.tf_output_dir}')
            return []

        pattern = os.path.join(self.tf_output_dir, '*.json')
        files = sorted(glob.glob(pattern))
        result = []
        for f in files:
            stack_name = os.path.basename(f).replace('.json', '')
            if self.filter_stack and stack_name != self.filter_stack:
                self.log(f'Skipping stack (ANSIBLE_STACK filter): {stack_name}')
                continue
            result.append((stack_name, f))
        return result

    def load_stack_data(self, file_path: str) -> Dict:
        try:
            with open(file_path, 'r') as f:
                data = json.load(f)
            self.log(f'Loaded: {file_path}')
            return data
        except Exception as e:
            self.log(f'Error loading {file_path}: {e}')
            return {}

    def process_host(self, hostname: str, host_data: Dict, stack_name: str) -> None:
        """Add host variables and group memberships for a single host."""
        hostvars = dict(host_data)

        # SSH settings (ansible.cfg handles most of this, belt-and-braces here)
        hostvars['ansible_ssh_common_args'] = (
            '-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null'
        )
        hostvars['ansible_python_interpreter'] = '/usr/bin/python3'
        hostvars['infra_stack'] = stack_name

        # Resolve relative SSH key paths to absolute using the Terraform stack dir
        # as the base (that's where the relative path was authored).
        key_file = hostvars.get('ansible_ssh_private_key_file', '')
        if key_file and not os.path.isabs(key_file):
            tf_stack_dir = os.path.join(self.repo_root, 'terraform', 'stacks', stack_name)
            hostvars['ansible_ssh_private_key_file'] = os.path.normpath(
                os.path.join(tf_stack_dir, key_file)
            )

        self.inventory['_meta']['hostvars'][hostname] = hostvars

        # ── Stack group (primary targeting group for playbooks) ──────────────
        self.add_host_to_group(f'stack_{stack_name}', hostname)

        # ── Environment group ────────────────────────────────────────────────
        env = host_data.get('environment', '')
        if env:
            self.add_host_to_group(f'env_{env}', hostname)

        # ── Tag-based groups ─────────────────────────────────────────────────
        tags = host_data.get('tags', {})
        if tags:
            if 'Application' in tags:
                self.add_host_to_group(f"app_{self.sanitize(tags['Application'])}", hostname)
            if 'Component' in tags:
                self.add_host_to_group(f"component_{self.sanitize(tags['Component'])}", hostname)
            if 'ServiceTier' in tags:
                self.add_host_to_group(f"tier_{self.sanitize(tags['ServiceTier'])}", hostname)
            if 'AnsibleRole' in tags:
                self.add_host_to_group(self.sanitize(tags['AnsibleRole']), hostname)
            if 'AnsibleGroup' in tags:
                self.add_host_to_group(self.sanitize(tags['AnsibleGroup']), hostname)

        # ── Universal vSphere group ──────────────────────────────────────────
        self.add_host_to_group('vsphere_vms', hostname)

        # Remove keys that clash with Ansible reserved keywords.
        # Their values have already been used for group assignment above.
        for reserved in ('environment', 'tags'):
            hostvars.pop(reserved, None)

    def build_inventory(self) -> None:
        stack_files = self.discover_stack_files()

        if not stack_files:
            self.log('No stack JSON files found. Have you run a deploy yet?')
            return

        for stack_name, file_path in stack_files:
            self.log(f'Processing stack: {stack_name}')
            tf_data = self.load_stack_data(file_path)

            if not tf_data:
                self.log(f'No data for stack: {stack_name}')
                continue

            # Terraform output structure: {"vm": {"hosts": {hostname: {...}}}}
            for service_type, service_data in tf_data.items():
                for hostname, host_data in service_data.get('hosts', {}).items():
                    self.process_host(hostname, host_data, stack_name)

        # Remove 'ungrouped' if we added real groups
        if 'ungrouped' in self.inventory['all']['children']:
            self.inventory['all']['children'].remove('ungrouped')

        self.log(f'Final inventory: {json.dumps(self.inventory, indent=2)}')

    def list_output(self) -> None:
        print(json.dumps(self.inventory, indent=2))

    def host_output(self, host: str) -> None:
        hostvars = self.inventory['_meta']['hostvars'].get(host, {})
        print(json.dumps(hostvars, indent=2))


def main():
    parser = argparse.ArgumentParser(
        description='Consolidated multi-stack Terraform dynamic inventory for Ansible'
    )
    parser.add_argument('--list', action='store_true', help='List all inventory')
    parser.add_argument('--host', help='Get variables for a specific host')
    parser.add_argument('--debug', action='store_true', help='Enable debug output')
    args = parser.parse_args()

    if args.debug:
        os.environ['ANSIBLE_INVENTORY_DEBUG'] = 'true'

    inv = ConsolidatedInventory()
    inv.build_inventory()

    if args.host:
        inv.host_output(args.host)
    else:
        inv.list_output()


if __name__ == '__main__':
    main()
