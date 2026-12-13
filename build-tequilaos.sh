#!/usr/bin/env bash
# TequilaOS : construit une ISO bootable (Debian 12 + Openbox, style verre dépoli)
# Usage : sudo ./build-tequilaos.sh [i386|amd64|amd64-uefi]     (défaut : i386, pour très vieux PC)
# Hôte : Debian ou Ubuntu, ~10 Go libres, connexion internet, 20 à 40 min.
# Corrige automatiquement un fichier enregistré avec des fins de ligne Windows (cause classique du code 127)
grep -q $'\r' "$0" 2>/dev/null && { sed 's/\r$//' "$0" > /tmp/tequila-build.sh; exec bash /tmp/tequila-build.sh "$@"; } # fin
set -euo pipefail
# En cas d'échec : affiche la commande fautive, son code (127 = commande introuvable) et la fin du journal
trap 'rc=$?; echo; echo "ÉCHEC (code $rc) ligne $LINENO : $BASH_COMMAND"; [ -f build.log ] && { echo "--- fin de build.log ---"; tail -40 build.log; }' ERR

TAG="${1:-i386}"                       # i386 | amd64 | amd64-uefi
ARCH="${TAG%-uefi}"; UEFI=0
if [ "$TAG" = amd64-uefi ]; then UEFI=1; fi
case "$ARCH" in
  i386)  FLAV=686;   BOOT="syslinux" ;;           # noyau sans PAE ; démarrage BIOS (vieux PC)
  amd64) FLAV=amd64; BOOT="syslinux,grub-efi" ;;  # BIOS + UEFI
  *) echo "Choix inconnu : $TAG (i386, amd64 ou amd64-uefi)"; exit 1 ;;
esac
[ "$(id -u)" = 0 ] || { echo "Lance en root : sudo $0 $ARCH"; exit 1; }
. /etc/os-release
if [ "${ID:-}" != debian ]; then
  echo "La construction demande Debian (le live-build d'Ubuntu est trop ancien)."
  echo "Sur Ubuntu : docker run --rm --privileged -v \"\$PWD\":/w -w /w debian:bookworm bash build-tequilaos.sh $ARCH"
  exit 1
fi
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y live-build wget curl cpio xorriso squashfs-tools mtools dosfstools syslinux syslinux-common \
  syslinux-utils isolinux grub-common grub-pc-bin grub-efi-amd64-bin grub-efi-ia32-bin file rsync xz-utils zstd \
  gnupg debootstrap procps ca-certificates

rm -rf tequilaos-build && mkdir tequilaos-build && cd tequilaos-build

lb config \
  --distribution bookworm \
  --architectures "$ARCH" \
  --linux-flavours "$FLAV" \
  --binary-images iso-hybrid \
  --debian-installer live \
  --debian-installer-gui false \
  --bootloaders "$BOOT" \
  --archive-areas "main contrib non-free-firmware" \
  --apt-recommends false \
  --iso-application TequilaOS --iso-volume TequilaOS \
  --bootappend-live "boot=live components quiet splash locales=fr_FR.UTF-8 keyboard-layouts=fr timezone=Europe/Paris"

# ---------- Installeur : copie TequilaOS sur le disque, en français ----------
mkdir -p config/includes.installer
cat > config/includes.installer/preseed.cfg <<'EOF'
d-i debian-installer/locale string fr_FR.UTF-8
d-i keyboard-configuration/xkb-keymap select fr
d-i time/zone string Europe/Paris
d-i clock-setup/utc boolean true
# Pas de compte root : l'utilisateur créé (avec SON mot de passe, demandé pendant l'installation) administre via sudo
d-i passwd/root-login boolean false
d-i grub-installer/only_debian boolean true
d-i grub-installer/with_other_os boolean true
d-i grub-installer/bootdev string default
d-i preseed/late_command string in-target sh -c 'rm -f /etc/lightdm/lightdm.conf.d/*autologin* /etc/lightdm/lightdm.conf.d/*live*' || true
EOF

# ---------- Paquets (volontairement minimalistes) ----------
mkdir -p config/package-lists
cat > config/package-lists/tequila.list.chroot <<'EOF'
xorg xserver-xorg-video-all xserver-xorg-input-libinput
lightdm lightdm-gtk-greeter dbus-x11 lxpolkit
openbox obconf menu tint2 picom feh imagemagick
pcmanfm lxterminal geany netsurf-gtk
network-manager network-manager-gnome alsa-utils
adwaita-icon-theme fonts-dejavu-core gvfs xdg-utils
sudo polkitd pkexec light-locker zenity gdebi
python3 python3-tk xclip ca-certificates locales
chromium chromium-l10n chromium-sandbox galculator lxrandr rofi xcape
firmware-linux-free firmware-linux-nonfree firmware-iwlwifi firmware-realtek firmware-atheros
EOF

# Chargeur de démarrage pour le disque dur (indispensable : l'installeur copie ce qui est dans l'image)
if [ "$UEFI" = 1 ]; then echo "grub-efi-amd64 grub-efi-amd64-signed shim-signed efibootmgr" > config/package-lists/grub.list.chroot
else echo "grub-pc" > config/package-lists/grub.list.chroot; fi

# .exe : Wine (32 bits sur i386 ; sur amd64 le support 32 bits est ajouté dans le hook plus bas)
if [ "$ARCH" = i386 ]; then echo "wine wine32" > config/package-lists/wine.list.chroot
else echo "wine wine64" > config/package-lists/wine.list.chroot; fi

R=config/includes.chroot_after_packages
mkdir -p $R/etc/skel/.config/{openbox,tint2,picom,gtk-3.0} $R/usr/share/themes/Tequila/openbox-3 $R/usr/local/bin $R/etc/lightdm/lightdm.conf.d $R/usr/share/applications $R/etc/systemd/system $R/usr/local/sbin

# ---------- Session live : compte garanti (utilisateur « user », mot de passe « live ») ----------
cat > $R/usr/local/sbin/tequila-live-login <<'EOF'
#!/bin/sh
# Crée / répare le compte de la session live : user / live
U=user
id "$U" >/dev/null 2>&1 || useradd -m -s /bin/bash -c "Tequila" "$U"
for g in sudo audio video cdrom plugdev netdev; do getent group "$g" >/dev/null && usermod -aG "$g" "$U"; done
echo "$U:live" | chpasswd
# Session live seulement : aucune demande de mot de passe pour les réglages système ni pour sudo
mkdir -p /etc/polkit-1/rules.d /etc/sudoers.d
cat > /etc/polkit-1/rules.d/50-tequila-live.rules <<'RULE'
polkit.addRule(function(action, subject) {
  if (subject.user == "user") { return polkit.Result.YES; }
});
RULE
echo "$U ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/tequila-live
chmod 440 /etc/sudoers.d/tequila-live
EOF
chmod +x $R/usr/local/sbin/tequila-live-login
cat > $R/etc/systemd/system/tequila-live-login.service <<'EOF'
[Unit]
Description=Compte de la session live TequilaOS (user / live)
ConditionPathExists=/run/live
After=live-config.service
Before=display-manager.service lightdm.service getty@tty1.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/tequila-live-login

[Install]
WantedBy=multi-user.target
EOF

# ---------- Session live : ouverture automatique (utilisateur « user », mot de passe « live ») ----------
cat > $R/etc/lightdm/lightdm.conf.d/50-live-autologin.conf <<'EOF'
[Seat:*]
autologin-user=user
autologin-user-timeout=0
autologin-session=openbox
user-session=openbox
EOF

# ---------- Session : lancement du bureau ----------
cat > $R/etc/skel/.config/openbox/autostart <<'EOF'
( [ -x ~/.fehbg ] && ~/.fehbg || feh --bg-fill /usr/share/backgrounds/tequila.png ) &
picom -b --config ~/.config/picom/"$(cat ~/.config/tequila/fx 2>/dev/null || echo picom)".conf
tequila-theme start &
[ "$(cat ~/.config/tequila/keys 2>/dev/null)" = super ] && xcape -e 'Super_L=Alt_L|F1' &
nm-applet &
setxkbmap "$(cat ~/.config/tequila/kbd 2>/dev/null || echo fr)" &
lxpolkit &
pcmanfm --desktop &
if [ -d /run/live ]; then xset s off; else xset s 600 600; fi
light-locker --lock-after-screensaver=5 &
EOF

# ---------- Effets : 3 modes (light = rien, picom = fondus [défaut], blur = vrai flou) ----------
cat > $R/etc/skel/.config/picom/light.conf <<'EOF'
backend = "xrender";
vsync = false;
shadow = false;
fading = false;
frame-opacity = 0.65;
inactive-opacity = 0.92;
EOF

cat > $R/etc/skel/.config/picom/picom.conf <<'EOF'
backend = "xrender";
vsync = false;
shadow = false;
fading = true;
fade-in-step = 0.07;
fade-out-step = 0.07;
fade-delta = 8;
frame-opacity = 0.65;
inactive-opacity = 0.92;
opacity-rule = [ "92:class_g = 'Lxterminal'" ];
EOF

cat > $R/etc/skel/.config/picom/blur.conf <<'EOF'
backend = "glx";
vsync = true;
shadow = false;
fading = true;
fade-in-step = 0.07;
fade-out-step = 0.07;
fade-delta = 8;
frame-opacity = 0.6;
inactive-opacity = 0.9;
blur-method = "dual_kawase";
blur-strength = 6;
blur-background-exclude = [ "window_type = 'dock'" ];
EOF

cat > $R/usr/local/bin/tequila-fx <<'EOF'
#!/bin/sh
# tequila-fx light | fade | blur
case "$1" in light) N=light;; blur) N=blur;; *) N=picom;; esac
mkdir -p ~/.config/tequila && echo "$N" > ~/.config/tequila/fx
pkill picom; picom -b --config ~/.config/picom/"$N".conf
EOF

# ---------- Réglages graphiques : écran de verrouillage, fond, effets ----------
cat > $R/usr/local/bin/tequila-settings <<'EOF'
#!/bin/sh
G=/etc/lightdm/lightdm-gtk-greeter.conf
while C=$(zenity --list --title="Paramètres Tequila" --width=400 --height=640 --column=Catégorie \
  "Thème : clair / sombre" "Couleur d'accent" "Barre des tâches : style" \
  "Applications dans la barre" "Bouton du menu" "Barre des tâches : position et taille" "Transparence et arrondis" "Horloge et date" \
  "Réinitialiser le thème" "Fond d'écran du bureau" "Effets : léger / fondu / flou" \
  "Wi-Fi et réseau" "Écran (résolution)" "Son" "Clavier (disposition)" "Touche des raccourcis" "Apparence des fenêtres (avancé)" \
  "Écran de verrouillage : image" "Écran de verrouillage : horloge" "Mot de passe de session" \
  "Assistant IA (fournisseur et clé)" "Raccourcis clavier (aide)" "À propos"); do
  case "$C" in
    "Thème : clair / sombre")
      M=$(zenity --list --title="Thème" --column=Mode light dark) || continue
      tequila-theme set mode "$M" ;;
    "Couleur d'accent")
      A=$(zenity --color-selection --title="Couleur d'accent") || continue
      tequila-theme set accent "$A" ;;
    "Barre des tâches : style")
      S=$(zenity --list --title="Style de la barre" --column=Style "Windows 10" "Windows 11" "macOS" "GNOME") || continue
      case "$S" in "Windows 10") L=win10;; "Windows 11") L=win11;; macOS) L=mac;; *) L=gnome;; esac
      tequila-theme set layout "$L" ;;
    "Applications dans la barre")
      L=$(tequila-theme apps-list | zenity --list --checklist --title="Applications dans la barre" --column="Épingler" --column=Id --column="Application" --hide-column=2 --print-column=2 --separator=, --width=420 --height=540) || continue
      tequila-theme set apps "$L" ;;
    "Bouton du menu")
      B=$(zenity --list --title="Bouton du menu" --column=Choix "Afficher" "Masquer") || continue
      case "$B" in Masquer) tequila-theme set menu 0 ;; *) tequila-theme set menu 1 ;; esac ;;
    "Barre des tâches : position et taille")
      P=$(zenity --list --title="Position (styles Windows)" --column=Position bottom top) || continue
      Z=$(zenity --scale --title="Hauteur de la barre" --min-value=28 --max-value=64 --value=40) || continue
      tequila-theme set position "$P" height "$Z" ;;
    "Transparence et arrondis")
      O=$(zenity --scale --title="Opacité de la barre (%)" --min-value=10 --max-value=100 --value=45) || continue
      RD=$(zenity --scale --title="Arrondis" --min-value=0 --max-value=24 --value=12) || continue
      tequila-theme set alpha "$O" radius "$RD" ;;
    "Horloge et date")
      HF=$(zenity --entry --title="Heure" --text="Format de l'heure (ex : %H:%M)" --entry-text="%H:%M") || continue
      DF=$(zenity --entry --title="Date" --text="Format de la date (ex : %d/%m/%Y ou %a %d %b). Vide = pas de date" --entry-text="%d/%m/%Y") || continue
      tequila-theme set clock "$HF" date "$DF" ;;
    "Réinitialiser le thème") tequila-theme reset ;;
    "Fond d'écran du bureau")
      F=$(zenity --file-selection --title="Choisis une image") || continue
      feh --bg-fill "$F" ;;
    "Effets : léger / fondu / flou")
      M=$(zenity --list --title="Effets" --column=Mode light fade blur) || continue
      tequila-fx "$M" ;;
    "Wi-Fi et réseau") nm-connection-editor ;;
    "Écran (résolution)") lxrandr ;;
    "Son") lxterminal -e alsamixer ;;
    "Clavier (disposition)")
      K=$(zenity --list --title="Clavier" --column=Disposition fr us be ch gb de es it) || continue
      mkdir -p ~/.config/tequila; echo "$K" > ~/.config/tequila/kbd; setxkbmap "$K" ;;
    "Touche des raccourcis")
      Q=$(zenity --list --title="Touche des raccourcis" --column=Touche "Ctrl + Alt" "Super (touche Windows)") || continue
      case "$Q" in Super*) tequila-keys super ;; *) tequila-keys ctrlalt ;; esac ;;
    "Apparence des fenêtres (avancé)") obconf ;;
    "Écran de verrouillage : image")
      F=$(zenity --file-selection --title="Choisis une image") || continue
      pkexec /usr/bin/cp "$F" /usr/share/backgrounds/tequila-lock
      pkexec /usr/bin/sed -i "s|^background=.*|background=/usr/share/backgrounds/tequila-lock|" $G ;;
    "Écran de verrouillage : horloge")
      FMT=$(zenity --entry --title="Horloge" --text="Format (ex : %H:%M  ou  %A %d %B)" --entry-text="%H:%M") || continue
      pkexec /usr/bin/sed -i "s|^clock-format=.*|clock-format=$FMT|" $G ;;
    "Mot de passe de session")
      P1=$(zenity --password --title="Nouveau mot de passe") || continue
      P2=$(zenity --password --title="Confirme le mot de passe") || continue
      if [ -z "$P1" ] || [ "$P1" != "$P2" ]; then zenity --error --text="Les mots de passe ne correspondent pas (ou sont vides)."; continue; fi
      printf '%s:%s\n' "$(id -un)" "$P1" | pkexec /usr/sbin/chpasswd && zenity --info --text="Mot de passe modifié. Il sera demandé au déverrouillage de l'écran." ;;
    "Assistant IA (fournisseur et clé)") tequila-ai --settings ;;
    "Raccourcis clavier (aide)") tequila-help ;;
    "À propos") zenity --info --title="TequilaOS" --text="TequilaOS\nBase Debian 12 + Openbox" ;;
  esac
done
EOF
chmod +x $R/usr/local/bin/tequila-fx $R/usr/local/bin/tequila-settings

# ---------- Assistant IA (discussion + actions rapides sur le texte sélectionné) ----------
cat > $R/usr/local/bin/tequila-ai <<'PYEOF'
#!/usr/bin/env python3
# Assistant Tequila : discussion + actions rapides sur du texte (résumer, corriger, traduire...)
import json, os, queue, sys, threading, urllib.error, urllib.request

CFG = os.path.expanduser("~/.config/tequila/ai.json")
SYSTEM = "Tu es Tequila, l'assistant intégré de TequilaOS. Réponds de façon concise, dans la langue de l'utilisateur."
PRESETS = {
    "Claude (Anthropic)": {"protocol": "anthropic", "base_url": "https://api.anthropic.com", "model": "claude-haiku-5-5"},
    "Gemini (Google)": {"protocol": "openai", "base_url": "https://generativelanguage.googleapis.com/v1beta/openai", "model": "gemini-2.5-flash"},
    "OpenAI": {"protocol": "openai", "base_url": "https://api.openai.com/v1", "model": "gpt-4o-mini"},
    "Local (Ollama / llama.cpp)": {"protocol": "openai", "base_url": "http://localhost:11434/v1", "model": "qwen2.5:1.5b"},
}


def load():
    try:
        with open(CFG) as f:
            return json.load(f)
    except Exception:
        return dict(PRESETS["Claude (Anthropic)"], api_key="", preset="Claude (Anthropic)")


def save(c):
    os.makedirs(os.path.dirname(CFG), exist_ok=True)
    fd = os.open(CFG, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(c, f)


def ask(messages, system=SYSTEM):
    c = load()
    base = c.get("base_url", "").rstrip("/")
    if c.get("protocol") == "anthropic":
        url = base + "/v1/messages"
        hdr = {"x-api-key": c.get("api_key", ""), "anthropic-version": "2023-06-01", "content-type": "application/json"}
        body = {"model": c["model"], "max_tokens": 1024, "system": system, "messages": messages}
    else:
        url = base + "/chat/completions"
        hdr = {"content-type": "application/json"}
        if c.get("api_key"):
            hdr["Authorization"] = "Bearer " + c["api_key"]
        body = {"model": c["model"], "messages": [{"role": "system", "content": system}] + messages}
    req = urllib.request.Request(url, json.dumps(body).encode(), hdr)
    try:
        with urllib.request.urlopen(req, timeout=120) as r:
            d = json.load(r)
    except urllib.error.HTTPError as e:
        raise RuntimeError("Erreur %s : %s" % (e.code, e.read().decode(errors="replace")[:300]))
    except Exception as e:
        raise RuntimeError("Connexion impossible : %s" % e)
    if c.get("protocol") == "anthropic":
        return "".join(b.get("text", "") for b in d["content"])
    return d["choices"][0]["message"]["content"]


def gui(open_settings=False):
    import tkinter as tk
    from tkinter import ttk
    root = tk.Tk()
    root.title("Assistant Tequila")
    root.geometry("540x580")
    log = tk.Text(root, wrap="word", state="disabled", padx=8, pady=8)
    log.pack(fill="both", expand=True)
    bar = tk.Frame(root)
    bar.pack(fill="x")
    entry = tk.Entry(bar)
    entry.pack(side="left", fill="x", expand=True, padx=6, pady=6)
    entry.focus_set()
    hist, q = [], queue.Queue()

    def show(who, txt):
        log.config(state="normal")
        log.insert("end", who + " : " + txt + "\n\n")
        log.config(state="disabled")
        log.see("end")

    def poll():
        while not q.empty():
            show(*q.get())
        root.after(200, poll)

    def send(_=None):
        t = entry.get().strip()
        if not t:
            return
        entry.delete(0, "end")
        show("Toi", t)
        hist.append({"role": "user", "content": t})

        def work():
            try:
                a = ask(hist)
            except Exception as e:
                hist.pop()
                q.put(("Erreur", str(e)))
                return
            hist.append({"role": "assistant", "content": a})
            q.put(("Tequila", a))
        threading.Thread(target=work, daemon=True).start()

    def settings():
        c = load()
        w = tk.Toplevel(root)
        w.title("Réglages de l'assistant")
        v = {k: tk.StringVar(value=c.get(k, "")) for k in ("preset", "protocol", "base_url", "model", "api_key")}
        tk.Label(w, text="Fournisseur").grid(row=0, column=0, sticky="w", padx=6, pady=3)
        cb = ttk.Combobox(w, textvariable=v["preset"], values=list(PRESETS), state="readonly", width=34)
        cb.grid(row=0, column=1, padx=6)

        def pick(_=None):
            for k, val in PRESETS[v["preset"].get()].items():
                v[k].set(val)
        cb.bind("<<ComboboxSelected>>", pick)
        for i, (k, label) in enumerate((("base_url", "Adresse"), ("model", "Modèle"), ("api_key", "Clé API")), 1):
            tk.Label(w, text=label).grid(row=i, column=0, sticky="w", padx=6, pady=3)
            tk.Entry(w, textvariable=v[k], width=37, show="*" if k == "api_key" else "").grid(row=i, column=1, padx=6)

        def ok():
            save({k: x.get().strip() for k, x in v.items()})
            w.destroy()
        tk.Button(w, text="Enregistrer", command=ok).grid(row=5, column=1, sticky="e", padx=6, pady=8)

    tk.Button(bar, text="Envoyer", command=send).pack(side="left")
    tk.Button(bar, text="⚙", command=settings).pack(side="left", padx=6)
    entry.bind("<Return>", send)
    c = load()
    if open_settings or (not c.get("api_key") and "localhost" not in c.get("base_url", "")):
        root.after(300, settings)
    poll()
    root.mainloop()


if __name__ == "__main__":
    if len(sys.argv) > 2 and sys.argv[1] == "--cli":
        try:
            print(ask([{"role": "user", "content": sys.argv[2] + "\n\n" + sys.stdin.read()}]))
        except Exception as e:
            print(e, file=sys.stderr)
            sys.exit(1)
    else:
        gui(open_settings="--settings" in sys.argv)
PYEOF
cat > $R/usr/local/bin/tequila-ai-quick <<'EOF'
#!/bin/sh
# Raccourci clavier : actions IA sur le texte sélectionné
T=$(xclip -o -selection primary 2>/dev/null)
[ -n "$T" ] || T=$(xclip -o -selection clipboard 2>/dev/null)
[ -n "$T" ] || { zenity --info --text="Sélectionne d'abord du texte."; exit 0; }
A=$(zenity --list --title="Tequila Intelligence" --width=320 --height=300 --column=Action \
  "Résumer" "Corriger l'orthographe" "Réécrire plus clairement" "Traduire en anglais" "Traduire en français" "Expliquer simplement") || exit 0
case "$A" in
  "Résumer") P="Résume ce texte en quelques phrases, dans sa langue." ;;
  "Corriger l'orthographe") P="Corrige l'orthographe et la grammaire de ce texte, sans changer le sens." ;;
  "Réécrire plus clairement") P="Réécris ce texte pour qu'il soit plus clair et plus fluide." ;;
  "Traduire en anglais") P="Traduis ce texte en anglais." ;;
  "Traduire en français") P="Traduis ce texte en français." ;;
  *) P="Explique ce texte simplement." ;;
esac
P="$P Réponds uniquement avec le résultat."
( sleep 120 ) | zenity --progress --pulsate --no-cancel --auto-close --text="Tequila réfléchit…" &
PROG=$!
R=$(printf '%s' "$T" | tequila-ai --cli "$P" 2>&1)
kill $PROG 2>/dev/null
printf '%s' "$R" | zenity --text-info --title="$A" --width=540 --height=380 --ok-label="Copier" --cancel-label="Fermer" \
  && printf '%s' "$R" | xclip -selection clipboard
EOF
chmod +x $R/usr/local/bin/tequila-ai $R/usr/local/bin/tequila-ai-quick

cat > $R/usr/share/applications/tequila-ai.desktop <<'EOF'
[Desktop Entry]
Type=Application
Name=Assistant Tequila
Comment=Discuter avec l'IA ou agir sur le texte sélectionné (raccourcis : voir l'aide)
Exec=tequila-ai
Icon=face-smile
Categories=Utility;
EOF
cat > $R/usr/share/applications/tequila-settings.desktop <<'EOF'
[Desktop Entry]
Type=Application
Name=Paramètres
Exec=tequila-settings
Icon=preferences-system
Categories=Settings;
EOF
mkdir -p $R/etc/chromium.d
echo 'export CHROMIUM_FLAGS="$CHROMIUM_FLAGS --password-store=basic"' > $R/etc/chromium.d/tequila

# ---------- Écran de verrouillage (light-locker + greeter personnalisable) ----------
cat > $R/etc/lightdm/lightdm-gtk-greeter.conf <<'EOF'
[greeter]
background=/usr/share/backgrounds/tequila.png
user-background=false
theme-name=Adwaita
icon-theme-name=Adwaita
font-name=DejaVu Sans 12
clock-format=%H:%M
indicators=~clock;~spacer;~session;~power
position=50%,center 45%,center
EOF

# ---------- Lancer .deb / .exe / .apk par double-clic ----------
cat > $R/etc/skel/.config/mimeapps.list <<'EOF'
[Default Applications]
application/vnd.debian.binary-package=gdebi.desktop
application/x-ms-dos-executable=wine.desktop
application/x-msdownload=wine.desktop
application/vnd.microsoft.portable-executable=wine.desktop
application/x-msi=wine.desktop
application/vnd.android.package-archive=tequila-apk.desktop
EOF

cat > $R/usr/share/applications/tequila-apk.desktop <<'EOF'
[Desktop Entry]
Type=Application
Name=Installer un APK Android
Exec=/usr/local/bin/tequila-apk %f
MimeType=application/vnd.android.package-archive;
NoDisplay=true
EOF

cat > $R/usr/local/bin/tequila-apk <<'EOF'
#!/bin/sh
if command -v waydroid >/dev/null 2>&1; then
  waydroid app install "$1" && zenity --info --text="APK installé dans Waydroid."
else
  zenity --warning --width=380 --text="Pour lancer un APK, il faut Waydroid : PC 64 bits récent avec GPU compatible, et il n'est pas inclus dans cette image. Voir https://docs.waydro.id"
fi
EOF
chmod +x $R/usr/local/bin/tequila-apk

# ---------- Moteur de thème : clair/sombre, accent, style de barre (Windows 10/11, macOS, GNOME), horloge + date ----------
cat > $R/usr/local/bin/tequila-theme <<'PYEOF'
#!/usr/bin/env python3
# Moteur de personnalisation TequilaOS : thème clair/sombre, accent, barre des tâches, horloge/date.
# Usage : tequila-theme start | apply | set clé valeur [clé valeur ...] | reset | apps-list
import json, os, re, subprocess, sys

H = os.path.expanduser("~")
CFG = H + "/.config/tequila/theme.json"
DEF = {"mode": "light", "accent": "#3b82f6", "layout": "win11", "position": "bottom",
       "height": 40, "alpha": 45, "radius": 12, "clock": "%H:%M", "date": "%d/%m/%Y", "menu": 1,
       "apps": "chromium,pcmanfm,lxterminal,galculator,geany,tequila-ai,tequila-settings"}


def load():
    c = dict(DEF)
    try:
        with open(CFG) as f:
            c.update(json.load(f))
    except Exception:
        pass
    return c


def put(path, txt):
    path = os.path.expanduser(path)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(txt)


def norm_color(v):
    m = re.match(r"rgba?\((\d+),\s*(\d+),\s*(\d+)", v)
    if m:
        return "#%02x%02x%02x" % tuple(min(int(x), 255) for x in m.groups())
    return v.lower() if re.match(r"^#[0-9a-fA-F]{6}$", v) else DEF["accent"]


def pal(c):
    d = c["mode"] == "dark"
    return {"bg": "#1e2233" if d else "#ffffff", "fg": "#eef2ff" if d else "#1b2433",
            "title": "#2a3050" if d else "#e8f0ff", "title2": "#1f2438" if d else "#d6e0f2",
            "menu": "#252b45" if d else "#eef3ff", "sub": "#9aa6c4" if d else "#6b7790"}


def bgblock(rad, n, h, pr, bc):
    return ("rounded = %d\nborder_width = 1\nborder_sides = TBLR\nborder_content_tint_weight = 0\n"
            "background_content_tint_weight = 0\n"
            "background_color = %s %d\nborder_color = %s %d\n"
            "background_color_hover = %s %d\nborder_color_hover = %s %d\n"
            "background_color_pressed = %s %d\nborder_color_pressed = %s %d\n\n") % (
        rad, n[0], n[1], bc[0], bc[1], h[0], h[1], bc[0], bc[1], pr[0], pr[1], bc[0], bc[1])


def tint2(c, kind):
    p, ac, r, a, lay, hgt = pal(c), c["accent"], c["radius"], c["alpha"], c["layout"], c["height"]
    ri = max(r - 4, 2)
    out = bgblock(r, (p["bg"], a), (p["bg"], a), (p["bg"], a), ("#ffffff", 25 if c["mode"] == "dark" else 80))
    out += bgblock(ri, (ac, 70), (ac, 80), (ac, 90), ("#ffffff", 0))
    out += bgblock(ri, (ac, 0), (ac, 35), (ac, 55), ("#ffffff", 0))
    out += bgblock(ri, (ac, 90), (ac, 100), (ac, 100), ("#ffffff", 0))
    isz, tt, tms, extra = 26, 1, "150 32", "strut_policy = follow_size\n"
    if kind == "dock":
        items, size, margin, pos = "LT", "40%% %d" % max(hgt + 24, 60), "0 8", "bottom center horizontal"
        extra = "autohide = 1\nautohide_show_timeout = 0.2\nautohide_hide_timeout = 0.6\nautohide_height = 3\nstrut_policy = none\n"
        isz, tt, tms = max(hgt + 4, 44), 0, "%d %d" % (max(hgt + 8, 48), max(hgt + 8, 48))
    elif kind == "top":
        items, size, margin, pos = "BPSC", "100% 26", "0 0", "top center horizontal"
    else:
        side = "top" if (lay == "gnome" or c["position"] == "top") else "bottom"
        pos = side + " center horizontal"
        if lay == "win10":
            items, size, margin = "BLTSC", "100%% %d" % hgt, "0 0"
        elif lay == "gnome":
            items, size, margin = "BLTPCS", "100%% %d" % hgt, "0 0"
        else:
            items, size, margin = "BLTSC", "96%% %d" % hgt, "0 8"
    if not c["menu"]:
        items = items.replace("B", "")
    one_line = kind == "top" or lay == "gnome"
    t1 = (c["date"] + "  " + c["clock"]).strip() if one_line else c["clock"]
    clock = "time1_format = %s\ntime1_font = Sans Bold 10\n" % t1
    if c["date"] and not one_line:
        clock += "time2_format = %s\ntime2_font = Sans 8\n" % c["date"]
    apps = "".join("launcher_item_app = /usr/share/applications/%s.desktop\n" % x for x in c["apps"].split(",")
                   if x and os.path.exists("/usr/share/applications/%s.desktop" % x))
    out += ("panel_items = %s\npanel_size = %s\npanel_margin = %s\npanel_padding = 6 3 6\npanel_background_id = 1\n"
            "panel_position = %s\npanel_layer = top\nwm_menu = 1\n%s\n"
            "button = new\nbutton_text = %s\nbutton_lclick_command = tequila-launcher\nbutton_font_color = #ffffff 100\n"
            "button_padding = 12 2\nbutton_background_id = 4\n\n"
            "launcher_padding = 4 2 6\nlauncher_icon_size = %d\nlauncher_icon_theme = Adwaita\nlauncher_tooltip = 1\n"
            "mouse_hover_icon_asb = 100 0 20\nmouse_pressed_icon_asb = 100 0 -15\n%s\n"
            "taskbar_mode = single_desktop\ntaskbar_padding = 2 2 4\ntask_text = %d\ntask_icon = 1\n"
            "task_maximum_size = %s\ntask_padding = 8 3 4\ntask_font_color = %s 100\ntask_active_font_color = %s 100\n"
            "task_background_id = 3\ntask_active_background_id = 2\n\n"
            "systray_padding = 4 2 4\nsystray_icon_size = 20\n\n%s"
            "clock_font_color = %s 100\nclock_padding = 8 0\nclock_tooltip = %%A %%d %%B %%Y\n"
            "clock_lclick_command = zenity --calendar\n") % (
        items, size, margin, pos, extra, "Activités" if lay == "gnome" else "Tequila", isz, apps, tt, tms,
        p["fg"], p["fg"], clock, p["fg"])
    return out


def obtheme(c):
    p, ac = pal(c), c["accent"]
    return """border.width: 1
padding.width: 8
padding.height: 5
window.handle.width: 0
window.client.padding.width: 0
window.active.border.color: %(ac)s
window.inactive.border.color: %(t2)s
window.active.client.color: %(ac)s
window.inactive.client.color: %(t2)s
window.active.title.separator.color: %(t)s
window.inactive.title.separator.color: %(t2)s
window.active.title.bg: flat solid
window.active.title.bg.color: %(t)s
window.inactive.title.bg: flat solid
window.inactive.title.bg.color: %(t2)s
window.active.label.bg: parentrelative
window.inactive.label.bg: parentrelative
window.active.label.text.color: %(fg)s
window.inactive.label.text.color: %(sub)s
window.label.text.justify: left
window.active.button.unpressed.bg: parentrelative
window.inactive.button.unpressed.bg: parentrelative
window.active.button.hover.bg: flat solid
window.active.button.hover.bg.color: %(ac)s
window.active.button.pressed.bg: flat solid
window.active.button.pressed.bg.color: %(ac)s
window.inactive.button.hover.bg: flat solid
window.inactive.button.hover.bg.color: %(ac)s
window.active.button.unpressed.image.color: %(fg)s
window.inactive.button.unpressed.image.color: %(sub)s
window.active.button.hover.image.color: #ffffff
window.active.button.pressed.image.color: #ffffff
window.inactive.button.hover.image.color: #ffffff
menu.border.color: %(ac)s
menu.border.width: 1
menu.title.bg: flat solid
menu.title.bg.color: %(t)s
menu.title.text.color: %(fg)s
menu.items.bg: flat solid
menu.items.bg.color: %(menu)s
menu.items.text.color: %(fg)s
menu.items.disabled.text.color: %(sub)s
menu.items.active.bg: flat solid
menu.items.active.bg.color: %(ac)s
menu.items.active.text.color: #ffffff
osd.bg: flat solid
osd.bg.color: %(menu)s
osd.label.text.color: %(fg)s
""" % {"ac": ac, "t": p["title"], "t2": p["title2"], "fg": p["fg"], "sub": p["sub"], "menu": p["menu"]}


def rofi(c):
    p, ac = pal(c), c["accent"]
    al = "%02x" % int(min(c["alpha"] + 35, 97) * 255 / 100)
    where = "center" if c["layout"] in ("mac", "gnome") else (
        "north west" if c["position"] == "top" else "south west")
    off = "" if where == "center" else "    x-offset: 8px;\n    y-offset: %s56px;\n" % (
        "" if c["position"] == "top" else "-")
    return """* { bg: %(bg)s%(al)s; fg: %(fg)s; ac: %(ac)s; }
window { location: %(w)s; anchor: %(w)s;
%(off)s    width: 560px; background-color: @bg; border: 1px; border-color: #ffffff55; border-radius: %(r)dpx; }
mainbox { padding: 12px; spacing: 8px; }
inputbar { padding: 8px; spacing: 8px; border-radius: %(ri)dpx; background-color: #ffffff22; text-color: @fg; }
prompt { text-color: @ac; }
entry { text-color: @fg; }
listview { lines: 9; scrollbar: false; spacing: 2px; }
element { padding: 6px; border-radius: %(ri)dpx; text-color: @fg; }
element selected.normal { background-color: @ac; text-color: #ffffff; }
""" % {"bg": p["bg"], "al": al, "fg": p["fg"], "ac": ac, "w": where, "off": off,
       "r": c["radius"], "ri": max(c["radius"] - 4, 2)}


def apply(c):
    p = pal(c)
    put("~/.config/tequila/theme.json", json.dumps(c))
    put("~/.config/tint2/tequila-main.tint2rc", tint2(c, "main"))
    put("~/.config/tint2/tequila-top.tint2rc", tint2(c, "top"))
    put("~/.config/tint2/tequila-dock.tint2rc", tint2(c, "dock"))
    put("~/.themes/Tequila/openbox-3/themerc", obtheme(c))
    put("~/.config/rofi/tequila.rasi", rofi(c))
    d = c["mode"] == "dark"
    put("~/.config/gtk-3.0/settings.ini", "[Settings]\ngtk-icon-theme-name=Adwaita\ngtk-font-name=DejaVu Sans 10\n"
        "gtk-application-prefer-dark-theme=%s\n" % ("true" if d else "false"))
    put("~/.config/gtk-3.0/gtk.css", ".background { background-color: rgba(%s,0.92); }\nbutton { border-radius: %dpx; }\n"
        "selection, *:selected { background-color: %s; color: #ffffff; }\n" % (
            "30,34,52" if d else "236,242,255", max(c["radius"] - 4, 2), c["accent"]))
    if os.environ.get("TEQUILA_NOSTART"):
        return
    subprocess.call(["openbox", "--reconfigure"], stderr=subprocess.DEVNULL)
    subprocess.call(["pkill", "-x", "tint2"])
    cfgs = ["dock", "top"] if c["layout"] == "mac" else ["main"]
    for k in cfgs:
        subprocess.Popen(["tint2", "-c", os.path.expanduser("~/.config/tint2/tequila-%s.tint2rc" % k)],
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)


def apps_list(c):
    sel, d, rows = c["apps"].split(","), "/usr/share/applications", []
    for f in os.listdir(d):
        if not f.endswith(".desktop"):
            continue
        try:
            with open(os.path.join(d, f), errors="replace") as fh:
                t = fh.read().split("[Desktop Action")[0]
        except Exception:
            continue
        if re.search(r"^(NoDisplay|Hidden)=true", t, re.M) or not re.search(r"^Type=Application", t, re.M):
            continue
        m = re.search(r"^Name=(.+)$", t, re.M)
        rows.append((f[:-8] in sel, f[:-8], m.group(1) if m else f[:-8]))
    for on, i, n in sorted(rows, key=lambda r: r[2].lower()):
        print("TRUE" if on else "FALSE")
        print(i)
        print(n)


def main(a):
    cmd = a[0] if a else "apply"
    c = load()
    if cmd == "apps-list":
        return apps_list(c)
    if cmd == "set":
        for k, v in zip(a[1::2], a[2::2]):
            if k not in DEF:
                sys.exit("clé inconnue : " + k)
            if k == "accent":
                v = norm_color(v)
            elif k == "apps":
                new = [x for x in v.split(",") if x]
                v = ",".join([x for x in c["apps"].split(",") if x in new] + [x for x in new if x not in c["apps"].split(",")])
            elif isinstance(DEF[k], int):
                v = int(float(v))
            c[k] = v
    elif cmd == "reset":
        c = dict(DEF)
    apply(c)


if __name__ == "__main__":
    main(sys.argv[1:])
PYEOF
cat > $R/usr/local/bin/tequila-launcher <<'EOF'
#!/bin/sh
# Menu des applications (bouton Tequila et raccourci clavier)
pkill -x rofi && exit 0
exec rofi -show drun -show-icons -theme "$HOME/.config/rofi/tequila.rasi"
EOF
cat > $R/usr/local/bin/tequila-help <<'EOF'
#!/bin/sh
if [ "$(cat ~/.config/tequila/keys 2>/dev/null)" = super ]; then
zenity --text-info --title="Raccourcis TequilaOS" --width=540 --height=470 --ok-label="Fermer" --cancel-label="Fermer" <<'TXT'
Touche principale : Super (la touche Windows, ⌘ sur un Mac,
entre Ctrl et Alt à gauche de la barre d'espace).

Super (appui court)   Menu des applications
Super + L             Verrouiller l'écran
Super + A             Assistant IA (discussion)
Super + Espace        IA sur le texte sélectionné
Super + E             Fichiers
Super + T             Terminal
Super + B             Navigateur (Chromium)
Super + F1            Cette aide
Alt + Tab             Changer de fenêtre
Alt + F4              Fermer la fenêtre

Pour utiliser Ctrl + Alt à la place : Paramètres > Touche des raccourcis.
TXT
else
zenity --text-info --title="Raccourcis TequilaOS" --width=540 --height=470 --ok-label="Fermer" --cancel-label="Fermer" <<'TXT'
Touche principale : Ctrl + Alt (maintiens les deux, puis appuie sur la lettre).

Ctrl+Alt+M            Menu des applications
Ctrl+Alt+L            Verrouiller l'écran
Ctrl+Alt+A            Assistant IA (discussion)
Ctrl+Alt+Espace       IA sur le texte sélectionné
Ctrl+Alt+E            Fichiers
Ctrl+Alt+T            Terminal
Ctrl+Alt+B            Navigateur (Chromium)
Ctrl+Alt+H            Cette aide
Alt + Tab             Changer de fenêtre
Alt + F4              Fermer la fenêtre

Pour utiliser la touche Super (Windows) : Paramètres > Touche des raccourcis.
TXT
fi
EOF
cat > $R/usr/local/bin/tequila-keys <<'PYEOF'
#!/usr/bin/env python3
# tequila-keys [ctrlalt|super]  : choisit la touche des raccourcis TequilaOS
# (usage interne à la construction : tequila-keys --rc fichier.xml ctrlalt)
import os, re, subprocess, sys

BINDS = [("l", "light-locker-command -l"), ("a", "tequila-ai"), ("space", "tequila-ai-quick"),
         ("e", "pcmanfm"), ("t", "lxterminal"), ("b", "chromium")]
MODES = {"super": ("W-", "A-F1", "W-F1"), "ctrlalt": ("C-A-", "C-A-m", "C-A-h")}


def keys(mode):
    mod, menu, helpk = MODES[mode]
    return [(mod + k, c) for k, c in BINDS] + [(menu, "tequila-launcher"), (helpk, "tequila-help")]


def rewrite(rc, mode):
    with open(rc) as f:
        s = f.read()
    for m in MODES:
        for k, _ in keys(m):
            s = re.sub(r'<keybind key="%s">.*?</keybind>\s*' % re.escape(k), "", s, flags=re.S)
    add = "".join('<keybind key="%s"><action name="Execute"><command>%s</command></action></keybind>\n' % kc
                  for kc in keys(mode))
    with open(rc, "w") as f:
        f.write(s.replace("</keyboard>", add + "</keyboard>", 1))


a = sys.argv[1:]
build = a[:1] == ["--rc"]
rc = a[1] if build else os.path.expanduser("~/.config/openbox/rc.xml")
a = a[2:] if build else a
mode = a[0] if a and a[0] in MODES else "ctrlalt"
rewrite(rc, mode)
if not build:
    os.makedirs(os.path.expanduser("~/.config/tequila"), exist_ok=True)
    with open(os.path.expanduser("~/.config/tequila/keys"), "w") as f:
        f.write(mode)
    subprocess.call(["pkill", "-x", "xcape"])
    if mode == "super":
        subprocess.Popen(["xcape", "-e", "Super_L=Alt_L|F1"], start_new_session=True)
    subprocess.call(["openbox", "--reconfigure"], stderr=subprocess.DEVNULL)
PYEOF
chmod +x $R/usr/local/bin/tequila-theme $R/usr/local/bin/tequila-launcher $R/usr/local/bin/tequila-help $R/usr/local/bin/tequila-keys

# ---------- Thème de fenêtres Openbox (barres de titre tequilaes) ----------
cat > $R/usr/share/themes/Tequila/openbox-3/themerc <<'EOF'
border.width: 1
padding.width: 8
padding.height: 5
window.handle.width: 0
window.client.padding.width: 0
window.active.border.color: #ffffff
window.inactive.border.color: #e3eaf7
window.active.client.color: #ffffff
window.inactive.client.color: #e3eaf7
window.active.title.separator.color: #ffffff
window.inactive.title.separator.color: #e3eaf7
window.active.title.bg: flat solid
window.active.title.bg.color: #e8f0ff
window.inactive.title.bg: flat solid
window.inactive.title.bg.color: #d6e0f2
window.active.label.bg: parentrelative
window.inactive.label.bg: parentrelative
window.active.label.text.color: #1b2433
window.inactive.label.text.color: #6b7790
window.label.text.justify: left
window.active.button.unpressed.bg: parentrelative
window.inactive.button.unpressed.bg: parentrelative
window.active.button.hover.bg: flat solid
window.active.button.hover.bg.color: #ffffff
window.active.button.pressed.bg: flat solid
window.active.button.pressed.bg.color: #b8c9ea
window.inactive.button.hover.bg: flat solid
window.inactive.button.hover.bg.color: #ffffff
window.active.button.unpressed.image.color: #1b2433
window.inactive.button.unpressed.image.color: #6b7790
window.active.button.hover.image.color: #1b2433
window.active.button.pressed.image.color: #1b2433
window.inactive.button.hover.image.color: #1b2433
menu.border.color: #ffffff
menu.border.width: 1
menu.title.bg: flat solid
menu.title.bg.color: #dfe9ff
menu.title.text.color: #1b2433
menu.items.bg: flat solid
menu.items.bg.color: #eef3ff
menu.items.text.color: #1b2433
menu.items.disabled.text.color: #8a95ab
menu.items.active.bg: flat solid
menu.items.active.bg.color: #b9d3ff
menu.items.active.text.color: #10203a
osd.bg: flat solid
osd.bg.color: #eef3ff
osd.label.text.color: #1b2433
EOF

# ---------- Applications GTK : coins arrondis et fond légèrement translucide ----------
cat > $R/etc/skel/.config/gtk-3.0/settings.ini <<'EOF'
[Settings]
gtk-icon-theme-name=Adwaita
gtk-font-name=DejaVu Sans 10
EOF
cat > $R/etc/skel/.config/gtk-3.0/gtk.css <<'EOF'
.background { background-color: rgba(236,242,255,0.92); }
button { border-radius: 8px; }
EOF

# ---------- Finalisation dans le chroot (fond d'écran + thème actif) ----------
mkdir -p config/hooks/normal
cat > config/hooks/normal/0100-tequila.hook.chroot <<'EOF'
#!/bin/sh
set -e
mkdir -p /usr/share/backgrounds
convert -size 1920x1080 radial-gradient:'#cfe3ff-#6c8dff' /usr/share/backgrounds/tequila.png
D=/etc/skel/.config/openbox
cp /etc/xdg/openbox/rc.xml /etc/xdg/openbox/menu.xml /etc/xdg/openbox/environment "$D"/ 2>/dev/null || true
perl -0pi -e 's|(<theme>\s*<name>)[^<]*|${1}Tequila|' "$D/rc.xml"
tequila-keys --rc "$D/rc.xml" ctrlalt
systemctl enable tequila-live-login.service
mkdir -p /etc/skel/.config/tequila && echo ctrlalt > /etc/skel/.config/tequila/keys
if [ "$(dpkg --print-architecture)" = amd64 ]; then
  dpkg --add-architecture i386 && apt-get update && apt-get install -y --no-install-recommends wine32:i386 || true
fi
EOF
chmod +x config/hooks/normal/0100-tequila.hook.chroot

# ---------- Construction ----------
lb build 2>&1 | tee build.log

ISO=$(ls ./*.iso | head -1)
mv "$ISO" "tequilaos-$TAG.iso"; ISO="tequilaos-$TAG.iso"
echo
ls -lh "$ISO"
# Vérifications de démarrage
if [ "$(dd if="$ISO" bs=1 skip=510 count=2 2>/dev/null | od -An -tx1 | tr -d ' \n')" = "55aa" ]; then
  echo "OK  : ISO hybride (démarre depuis une clé USB ou un CD, en BIOS)"
else echo "ATTENTION : signature de démarrage absente, l'ISO risque de ne pas démarrer"; fi
if [ "$ARCH" = amd64 ] && command -v xorriso >/dev/null; then
  xorriso -indev "$ISO" -find /EFI -maxdepth 2 2>/dev/null | grep -qi "bootx64" \
    && echo "OK  : démarrage UEFI présent" || echo "ATTENTION : démarrage UEFI introuvable"
fi
echo
echo "Test sans graver (QEMU) : qemu-system-$([ "$ARCH" = i386 ] && echo i386 || echo x86_64) -m 1024 -cdrom $ISO"
echo "Sur clé USB : balenaEtcher, Rufus (mode DD) ou  dd if=$ISO of=/dev/sdX bs=4M status=progress"
echo "Au démarrage, choisis « Live » pour essayer, ou « Install » pour installer sur le disque."
