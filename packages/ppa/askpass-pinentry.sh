#!/bin/sh
# SSH_ASKPASS helper: asks for the SSH key passphrase in a graphical
# pinentry dialog and hands it to ssh-add on stdout.  Used by
# scripts/release.sh to load the Launchpad upload key into ssh-agent.
pin_bin="${PINENTRY:-$(command -v pinentry-qt || command -v pinentry-gnome3 || command -v pinentry-gtk || command -v pinentry)}"
printf 'SETTITLE agtop PPA upload\nSETDESC %s\nSETPROMPT Passphrase:\nSETTIMEOUT 240\nGETPIN\nBYE\n' "$1" \
  | "$pin_bin" 2>/dev/null \
  | python3 -c 'import sys, urllib.parse
for line in sys.stdin:
    if line.startswith("D "):
        sys.stdout.write(urllib.parse.unquote(line[2:].rstrip("\n")))'
printf '\n'
