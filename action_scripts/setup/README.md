# monOpus service setup

Run `.\action_scripts\setup\Install-Monitor-Host.ps1` from an elevated Windows PowerShell window in the repository root. The installer asks only for the API key. On first start, the service obtains the monitoring point ID from the API and saves it in `main.cfg`. See the root README for parameters, service name, configuration path, and installation log.

`Update-Monitoring.ps1` is an older remote deployment tool for scheduled tasks. It is not part of the service installer.

For sequential deployment of the service to other servers, use `..\Deploy-Monitor-Host.ps1`. See [the deployment instructions](../Deploy-Monitor-Host.md).
