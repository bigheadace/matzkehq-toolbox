# Serving the toolbox from matzkehq.com

`irm https://matzkehq.com/win | iex` needs one address, `/win`, that returns the script as plain text.

1. Run `.\Compile.ps1`.
2. Copy `dist\win` to the web server, for example to `/srv/toolbox/win`.
3. Optional: copy `hosting\toolbox.html` and `docs\toolbox.png` to the same folder for a page at `/toolbox`.
4. Add the block from `Caddyfile` or `nginx.conf` to the existing matzkehq.com site.
5. Check it from another network:

```powershell
(irm https://matzkehq.com/win).Substring(0, 60)
```

That should print the start of the script, not HTML.

Repeat steps 1 and 2 to publish an update.

## Keep it safe

Everyone who runs the command gives this file administrator rights on their PC. Only you should be able to
write to that folder, and the address must use HTTPS. Share the command with `https://` in it: without
it, PowerShell starts with an unencrypted request.
