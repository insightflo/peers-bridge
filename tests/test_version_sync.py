"""Guard against version drift across hub, plugin, README, and mobile app."""

from pathlib import Path
import re


ROOT = Path(__file__).resolve().parents[1]


def test_versions_stay_in_sync_across_repo() -> None:
    hub_version = (ROOT / "VERSION").read_text(encoding="utf-8").strip()
    assert re.fullmatch(r"\d+\.\d+\.\d+", hub_version), f"Invalid VERSION: {hub_version!r}"

    # plugin.yaml
    plugin_text = (ROOT / "plugin.yaml").read_text(encoding="utf-8")
    m_plugin = re.search(r"^version:\s*([0-9]+\.[0-9]+\.[0-9]+)\s*$", plugin_text, re.M)
    assert m_plugin, "Missing version in plugin.yaml"
    assert m_plugin.group(1) == hub_version, f"plugin.yaml {m_plugin.group(1)} != VERSION {hub_version}"

    # apps/mobile/pubspec.yaml
    pubspec_text = (ROOT / "apps/mobile/pubspec.yaml").read_text(encoding="utf-8")
    m_pub = re.search(r"^version:\s*([0-9]+\.[0-9]+\.[0-9]+)\+\d+\s*$", pubspec_text, re.M)
    assert m_pub, "Missing version in apps/mobile/pubspec.yaml"
    assert m_pub.group(1) == hub_version, f"pubspec.yaml {m_pub.group(1)} != VERSION {hub_version}"

    # apps/mobile/lib/models/hub_models.dart (kAppVersion defaultValue or const)
    models_text = (ROOT / "apps/mobile/lib/models/hub_models.dart").read_text(encoding="utf-8")
    m_app = re.search(r"kAppVersion\s*=\s*(?:String\.fromEnvironment\([\s\S]*?defaultValue:\s*)?'([0-9]+\.[0-9]+\.[0-9]+)'", models_text)
    assert m_app, "Missing kAppVersion in apps/mobile/lib/models/hub_models.dart"
    assert m_app.group(1) == hub_version, f"kAppVersion {m_app.group(1)} != VERSION {hub_version}"

    go_version_path = ROOT / "internal" / "version" / "version.go"
    if go_version_path.exists():
        go_text = go_version_path.read_text(encoding="utf-8")
        m_go = re.search(r"^[ \t]*(?:const[ \t]+|var[ \t]+)?Version\s*=\s*\"([0-9]+\.[0-9]+\.[0-9]+)\"\s*$", go_text, re.M)
        assert m_go, "Missing Version in internal/version/version.go"
        assert m_go.group(1) == hub_version, f"internal/version/version.go {m_go.group(1)} != VERSION {hub_version}"

    # Python bridge/client version constants across all bundled scripts.
    for filename, constant in (
        ("openbot_bridge.py", "BRIDGE_VERSION"),
        ("herdr_bridge.py", "BRIDGE_VERSION"),
        ("grokbot_bridge.py", "BRIDGE_VERSION"),
        ("peers_client.py", "CLIENT_VERSION"),
        ("service_bridge.py", "BRIDGE_VERSION"),
        ("cli_bridge.py", "BRIDGE_VERSION"),
    ):
        source = (ROOT / filename).read_text(encoding="utf-8")
        m_py = re.search(rf"^{constant}\s*=\s*\"([0-9]+\.[0-9]+\.[0-9]+)\"\s*$", source, re.M)
        assert m_py, f"Missing {constant} in {filename}"
        assert m_py.group(1) == hub_version, f"{filename} {m_py.group(1)} != VERSION {hub_version}"
