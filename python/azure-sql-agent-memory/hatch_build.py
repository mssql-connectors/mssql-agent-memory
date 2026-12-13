from pathlib import Path

from hatchling.builders.hooks.plugin.interface import BuildHookInterface


class SqlResourcesHook(BuildHookInterface):
    def initialize(self, version, build_data):
        root = Path(self.root)
        source = root / "sql"
        if not source.is_dir():
            source = root.parent.parent / "sql"
        if not source.is_dir():
            raise FileNotFoundError("Shared SQL schema resources are missing")
        destination = "azure_sql_agent_memory/sql" if self.target_name == "wheel" else "sql"
        build_data["force_include"][str(source)] = destination
