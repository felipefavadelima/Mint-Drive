# Mint Drive 2.2.0

[Português](README.md) · English

Mint Drive aims to bring the streaming experience of Google Drive for desktop to Linux Mint. Browse multiple accounts in Nemo, open files on demand and monitor transfers from the system tray. This independent project uses Rclone and is unaffiliated with Google.

![Account dashboard with fictional profiles](docs/screenshots/dashboard-en.png)

![Startup and desktop settings](docs/screenshots/settings-en.png)

## 1. Get the installer

On GitHub, choose **Code → Download ZIP**, extract the archive, open the folder containing the script, right-click empty space and choose **Open in Terminal**. You can also download just `instalar_google_drive_mint.sh` using its download button.

Use an interactive Linux Mint desktop session with internet access, a browser and APT. Mint Drive requires a systemd user session, Python 3.10 or later, GTK 3 and FUSE 3. The installer recognizes x86-64 and ARM64. Local testing used x86-64.

## 2. Set up Google Drive access

Create an OAuth desktop client once. If you already have one with the Drive API enabled, check your test users and skip to installation.

1. Sign in to [Google Cloud](https://console.cloud.google.com/). Open the project selector, click **New project**, enter a name and select the new project. Keep the same project selected throughout setup.
2. Open the [Google Drive API](https://console.cloud.google.com/apis/library/drive.googleapis.com) and click **Enable**. If you see **Manage**, it is already enabled.
3. In [Google Auth Platform](https://console.cloud.google.com/auth/overview), choose **Get started**. Enter the app name, support email and contact email. For personal Gmail, select **External**. Internal apps are limited to their organization. Review the terms and complete setup if you agree.
4. For an app in testing, open [Audience](https://console.cloud.google.com/auth/audience), choose **Add users**, enter each Google account you intend to connect and save. Verify that each address appears in the test user table.
5. Open [Clients](https://console.cloud.google.com/auth/clients), select **Create client → Desktop app**, enter a name and click **Create**. Download the JSON while the dialog is open or save both the client ID and secret. Keep credentials in a private folder outside the repository and mounted drives.

Mint Drive requests full Drive access to read, edit and delete files. Review the app and permissions before consenting. External apps in testing may require authorization again after seven days. Consult the [Rclone OAuth guide](https://rclone.org/drive/#making-your-own-client-id) for scopes, publishing and verification. Organization policies may restrict access.

## 3. Install and connect your first account

Run as your regular user. Use `--lang pt` for Portuguese. Without a language option the installer chooses English for English locales and Portuguese otherwise.

```bash
bash instalar_google_drive_mint.sh --lang en
```

1. If dependencies are missing, enter your system password when prompted by APT. The installer downloads Rclone 1.76.1, verifies its SHA-256 checksum and tests mounting with disposable local files.
2. Press **Enter** to accept the recommended menu option or **1** to add an account. Press **Enter** to accept the suggested short name, display name and cache limit. Short names start with a lowercase letter and allow lowercase letters, digits, underscores and hyphens up to 32 characters. The default 200 GiB per-account cache grows on demand.
3. Enter the full path to your downloaded desktop client JSON. Alternatively, leave it blank to enter the client ID and secret manually. Secret input is hidden.
4. Answer **y** if Rclone asks to use the local browser. If the browser stays closed, open the local URL from the terminal on the same computer. Select your test account and review the requested permissions. For **My Drive**, answer **n** to the Shared Drive prompt if shown. For a shared drive choose **y** and select the drive.
5. Setup checks account identity and opens the dashboard. Look for **Verified** in the Connection column and click **Open folder**. The default folder is `~/GoogleDrive/personal`. To test writes, create a disposable file, close it, wait for uploads to finish and check Drive in your browser.
6. For another account, choose **Add Google account**, select a different short name and reuse the OAuth client by number where allowed. Authorize each account separately.

## Updates and language changes

Run the new installer as the same user with the desired language option. Close open files and let uploads finish before quitting the indicator. If the old panel is running, exit it and reopen **Mint Drive** from the Mint menu. Existing profiles retain their names, mounts and caches. External programs may use their own language.

## Daily use

- Startup mounts stopped accounts and checks connectivity. A blue badge indicates queued or active uploads.
- **Settings** controls dashboard startup and desktop shortcuts. Each drive also has a user service. To prevent mounting at login, turn off dashboard startup and disable the corresponding service after safely unmounting it.
- **Rename drive** updates the display name and managed shortcut. The mount path uses the original short name.
- Closing a file may leave changes queued. Check **Recent activity** before shutdown. **Quit and unmount drives** keeps the indicator open if a drive is busy or uploads are pending.
- Deletions in the mount affect cloud files. **Download offline copy** creates an independent copy. Local edits to that copy stay on the computer. Google Docs, Sheets and Slides in the mount open as browser links.

## Troubleshooting

| Symptom | Action |
|---|---|
| 403 access denied | Check the selected project, API and exact test account. Restart authorization. Organization administrators may restrict apps. |
| Expired authorization | Choose **Reconnect account** using the original account and drive root. |
| FUSE check fails | Run in a Mint desktop terminal. Check FUSE 3 and mount permissions. |
| Drive unavailable | Check **Diagnostics** and **Mount drive**. Move local files outside the mount point. Keep the cache while uploads are pending. |

To inspect the source and installed guide without installing, extract to a new directory.

```bash
bash instalar_google_drive_mint.sh --lang en --extract mint-drive-sources
```

Reopen the setup menu with `python3 ~/.local/share/mint-drive/mint_drive.py manage`. The installed guide is at `~/.local/share/mint-drive/LEIA-ME_Mint_Drive.md`. To disable a service after safely unmounting its drive, run `systemctl --user disable mint-drive@personal.service`, replacing `personal` with the short name. Use `enable` to restore it.

## Privacy

Account settings and tokens are stored under `~/.config/mint-drive/`. Keep OAuth JSON files, tokens, mounted folders, caches and account settings out of Git. Review diagnostics and screenshots before sharing them.

## Development

Mint Drive was developed with assistance from GPT-6.2 Sol.
