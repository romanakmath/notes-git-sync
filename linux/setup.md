# Linux peer (systemd timer)

Runs the same commit → fetch → **merge** → push loop as macOS launchd and
Android Termux, without macOS notifications (`osascript` falls back to stderr
so `journalctl` records messages).

## Setup

1. Generate a dedicated SSH key for the sync user:
   ```bash
   ssh-keygen -t ed25519 -f ~/.ssh/notes_git -C "linux notes sync"
   ```
   Append `~/.ssh/notes_git.pub` to the bare repo account's `authorized_keys`
   (`/home/git/.ssh/authorized_keys`, owner `git`, mode `600`).

2. Clone the vault and set a commit identity:
   ```bash
   GIT_SSH_COMMAND="ssh -i ~/.ssh/notes_git -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=accept-new" \
     git clone ssh://git@<tailnet-ip>/home/git/repos/notes.git ~/Notes
   git -C ~/Notes config user.name "<name>"
   git -C ~/Notes config user.email "<email>"
   ```

3. Write `~/.config/notes-sync.conf` (`chmod 600`):
   ```bash
   TAILNET_URL="ssh://git@<tailnet-ip>/home/git/repos/notes.git"
   GIT_KEY="$HOME/.ssh/notes_git"
   ```

4. Install scripts and systemd units:
   ```bash
   mkdir -p ~/bin
   install -m 755 bin/notes-sync.sh ~/bin/notes-sync.sh
   install -m 755 bin/notes-conflict-scan.sh ~/bin/notes-conflict-scan.sh
   sed -e "s|__USER__|$USER|g" -e "s|__HOME__|$HOME|g" systemd/notes-sync.service \
     | sudo tee /etc/systemd/system/notes-sync.service >/dev/null
   sudo cp systemd/notes-sync.timer /etc/systemd/system/notes-sync.timer
   sudo systemctl daemon-reload
   sudo systemctl enable --now notes-sync.timer
   ```

5. Check:
   ```bash
   sudo systemctl start notes-sync.service
   systemctl status notes-sync.timer
   journalctl -u notes-sync.service -n 20
   ```
