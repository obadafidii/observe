"""Writes the dashboard and the alerts in this folder.

    pixi run mojo run -I . max/generate.mojo          writes them
    pixi run mojo run -I . max/generate.mojo check    fails if they're old
"""

from std.sys import argv

from observe import max_alerts, max_dashboard


def main() raises:
    var dashboard = max_dashboard()
    var alerts = max_alerts(job="max", first_token=2)
    if len(argv()) > 1:
        dashboard.check("max/dashboard.json")
        alerts.check("max/alerts.yml")
        return
    dashboard.save("max/dashboard.json", overwrite=True)
    alerts.save("max/alerts.yml", overwrite=True)
