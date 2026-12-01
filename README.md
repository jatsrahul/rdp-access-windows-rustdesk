# rdp-access-windows-rustdesk

Turn on Remote Desktop (RDP) on a Windows laptop with one clone and one command, and keep it on. After setup you can open the laptop from the **Windows App** on a Mac or **Remote Desktop Connection** on another Windows PC.

Works on Windows 10 and 11, **including Home**. Windows Home has no Remote Desktop host, so on Home the same setup uses RustDesk instead (see [Windows Home](#windows-home)).

If the laptop runs Windows Pro, Enterprise or Education and you want only what is built into Windows (no RustDesk anywhere), use [rdp-access-windows](https://github.com/jatsrahul/rdp-access-windows).

It is meant for your own laptop. The settings page runs locally and your name and password stay on the laptop.

![test](https://github.com/jatsrahul/rdp-access-windows-rustdesk/actions/workflows/test.yml/badge.svg)

## Set it up

Open **PowerShell** or **Terminal** on the Windows laptop and run:

```
winget install --id Git.Git -e
```

(skip that line if Git is already installed; close and reopen the terminal after it), then:

```
git clone https://github.com/jatsrahul/rdp-access-windows-rustdesk.git
cd rdp-access-windows-rustdesk
.\setup.cmd
```

Windows asks once for administrator rights. Say yes.

**First run only**, a settings page opens in your browser (it lives on the laptop itself, at `http://127.0.0.1`). Fill in:

- **Laptop name** - what you will type as "PC name" on the other device
- **User name** and **password** - what you will sign in with
- whether to connect from other networks too (Tailscale, see below)

Press **Save**. The page then shows what is done, whether a restart is needed, whether Tailscale is needed, and exactly what to type on the other device.

Running `setup.cmd` again later does **not** open the page again. It re-applies the saved settings.

## Commands

After setup, the `rdp-access` command works from any new terminal window.

| Command | What it does |
|---|---|
| `rdp-access gui` | Opens the settings page again. It shows the saved laptop name and user name; press **Show** to see the saved password. Change anything and press Save. |
| `rdp-access status` | Checklist of everything, plus "restart needed: yes/no" and "Tailscale needed: yes/no". |
| `rdp-access repair` | Re-applies everything right now. |
| `rdp-access off` | Turns Remote Desktop off and pauses self-heal. `rdp-access repair` turns it back on. |
| `rdp-access uninstall` | Turns Remote Desktop off, removes the self-heal task and deletes the saved name and password. |

## What is needed

| | Needed? |
|---|---|
| **Windows edition** | Any. Pro, Enterprise and Education use Remote Desktop. Home uses RustDesk (installed by setup). |
| **Git** | Yes, only to clone. `winget install --id Git.Git -e` |
| **Other packages** | None. It uses the PowerShell that is built into Windows. |
| **Tailscale** | **Pro/Enterprise/Education only, and only to connect from a different network** (home to office, mobile hotspot, another city). On the same Wi-Fi or office network it is not needed; untick the box on the settings page. If the box is ticked, setup installs Tailscale by itself (through winget, or the official installer if winget is missing). |
| **Tailscale sign-in** | **Yes, once, if you use Tailscale.** It cannot be skipped: signing in is what ties the laptop to your account. The settings page opens the sign-in link for you. Sign in to the **same Tailscale account** on the device you connect from. |
| **Restart** | **Only if you changed the laptop name.** Everything else works straight away. The settings page and `rdp-access status` both say whether one is pending. |

Free Tailscale accounts work. One thing to do once in the Tailscale admin console: open **Machines**, find this laptop, and choose **Disable key expiry**. Otherwise Tailscale asks you to sign in again after about 180 days.

## Connect from the other device

1. Install and sign in to Tailscale there too (only if you ticked the Tailscale box).
2. Open the **Windows App** (Mac) or **Remote Desktop Connection** (Windows).
3. Add a PC. **PC name**: the one shown under "How to connect" (`rdp-access status` shows it too).
4. Sign in with the user name and password you saved.

## Windows Home

Microsoft leaves the Remote Desktop host out of Windows Home (10 and 11), so the Windows App cannot connect to a Home laptop. Tools that patch Windows to force it break with Windows updates and get removed by Defender, so this project does not use them.

On Home, setup does this instead, with the same settings page and the same commands:

- installs **RustDesk** (free, open source) as a Windows service, through winget or the signed installer from RustDesk's GitHub releases
- sets RustDesk's permanent password to **the same password you saved**
- shows the laptop's **RustDesk ID** on the settings page and in `rdp-access status`

To connect, install RustDesk on the other device (Mac, Windows, phone - rustdesk.com), enter the ID, then the password. It works from any network, so Tailscale is not needed and is not installed on Home. The connection is set up through RustDesk's public servers, so use a long password.

If the laptop is later upgraded to Pro, self-heal switches Remote Desktop on by itself within the hour and the Windows App works from then on.

## What setup changes on the laptop

- Turns on Remote Desktop with Network Level Authentication, and opens the Windows firewall group for it.
- Creates the user you named (or, if the name already exists, changes that user's password), sets the password to never expire, and adds the user to **Remote Desktop Users** (and **Administrators** if you ticked that box).
- Renames the laptop if you entered a different name.
- While plugged in: no sleep, no hibernate, and closing the lid does nothing. Battery settings are left alone.
- Installs Tailscale if you ticked the box.
- Copies itself to `C:\ProgramData\rdp-access-windows` and puts the `rdp-access` command on PATH, so it keeps working even if you delete the cloned folder.
- Adds a scheduled task, **rdp-access-windows self-heal**.

## Self-heal

The scheduled task runs as SYSTEM **at every startup, every hour, and every day at 09:00** (if the laptop was off at 09:00 it runs as soon as it is back on). Each run checks and puts back, without asking:

- Remote Desktop on, its service running, its firewall rules open
- the user present, enabled, in the right groups, password set to never expire
- **the saved password still works** - if someone changed it, it is set back to the saved one
- the laptop name (a changed name is set back; it takes effect at the next restart)
- sleep and lid settings
- the Tailscale service running
- on Windows Home: the RustDesk service running and its password equal to the saved one

It writes one line per run to `C:\ProgramData\rdp-access-windows\heal.log`.

What it cannot fix by itself: the laptop being switched off, having no internet, running on battery with the lid closed, or Tailscale having been signed out (that needs you: `rdp-access gui`).

## Where the name and password are kept

In `C:\ProgramData\rdp-access-windows\config.json`. The password is encrypted with Windows' own data protection (DPAPI, tied to this machine), and the folder is readable only by Administrators and SYSTEM. It is kept so that self-heal can restore it and so that the settings page can show it to you.

This means **anyone with administrator rights on the laptop can see the RDP password** with `rdp-access gui`. Use a password that is used nowhere else.

## Good to know

- **Use a new user name** rather than the name of an account you sign in to with a Microsoft account (an email address). Saving an existing name changes that account's password.
- A new user gets its own empty desktop. To see your usual desktop and apps remotely, sign in with your usual Windows account instead: make sure it has a password and enter that same user name and password on the settings page.
- Remote Desktop is never opened to the internet. From outside your network it is reachable only through Tailscale, by devices signed in to your account. Do not forward port 3389 on your router.
- Works on Windows 10 and 11, every edition.

## Tests

Every change is run end to end on real Windows machines (GitHub Actions, Windows Server 2022 and 2025, Windows PowerShell 5.1), in both the Remote Desktop path and the Home path: first-run page, save, installs, the self-heal task running as SYSTEM, and deliberate breakage (Remote Desktop switched off, password changed, user disabled and removed from its group) that self-heal has to undo. See `tests/ci.ps1`.

Not covered by the automated run: an actual incoming connection from another device, the Tailscale sign-in, and a real Home-edition laptop (the Home path is forced on a test machine).

## Remove it

```
rdp-access uninstall
```

The Windows user, Tailscale and the `C:\ProgramData\rdp-access-windows` folder stay; remove them by hand if you no longer want them.

## License

MIT
