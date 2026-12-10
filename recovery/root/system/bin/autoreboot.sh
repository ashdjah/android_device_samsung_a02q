#!/system/bin/sh
#
# autoreboot.sh - TWRP guvenlik agi (SM-A025F / a02q)
#
# Amac: TWRP acildiktan sonra 45 saniye icinde hicbir girdi (dokunmatik,
# tus, fare) gelmezse cihazi sisteme yeniden baslatir. Dokunmatik surucu
# calismadiginda cihaz TWRP'de kilitli kalip boot dongusune giriyor;
# bu betik o donguyu kirar.
#
# KULLANIM:
#   /system/bin/autoreboot.sh           (init baslatir)
#   /system/bin/autoreboot.sh cancel    geri sayimi ve servisi oldurur
#
# Iptal (bu oturumda TAMAMEN durur, reboot'a kadar geri gelmez):
#   - adb shell touch /tmp/ready
#   - adb shell touch /tmp/-ready
#   - adb shell /system/bin/autoreboot.sh cancel
#   - Ekrana dokun / ses veya power tusuna bas / USB fareyi oynat
#   - /tmp/no-autoreboot veya /cache/.no-autoreboot
#   - /sys/class/udc/*/state = configured (PC veya Termux bagli)
#   - TWRP ayarlari degisirse (/data/.twrps)
#
# Log: /tmp/autoreboot.log  (ve /tmp/recovery.log)
#
# #9 duzeltmesi:
#   - iptal, once watcher alt sureclerini bekler ve oldurur; artik
#     arka planda sonsuza kadar donen surec kalmaz
#   - geri sayim bittikten sonra VE reboot'tan hemen once TWRP islem
#     durumu tekrar kontrol edilir; yedek/restore/zip kurulumu sirasinda
#     cihaz reboot edilmez
#   - islem bitene kadar beklenir (en fazla AUTOREBOT_OP_WAIT saniye)
#
# Test kancalari (varsayilanlar cihazdaki davranisi korur):
#   AUTOREBOT_TMP, AUTOREBOT_CACHE, AUTOREBOT_RECOVERY_LOG,
#   AUTOREBOT_DELAY, AUTOREBOT_OP_WAIT, AUTOREBOT_REBOOT
#

TMP="${AUTOREBOT_TMP:-/tmp}"
CACHE="${AUTOREBOT_CACHE:-/cache}"
RECOVERY_LOG="${AUTOREBOT_RECOVERY_LOG:-/tmp/recovery.log}"
DELAY="${AUTOREBOT_DELAY:-45}"
OP_WAIT="${AUTOREBOT_OP_WAIT:-600}"
REBOOT_CMD="${AUTOREBOT_REBOOT:-reboot}"

LOG="$TMP/autoreboot.log"
HIT="$TMP/autoreboot.hit"
STOP="$TMP/autoreboot.stop"
PIDFILE="$TMP/autoreboot.pid"
WATCHFILE="$TMP/autoreboot.watch"

# Boot basarisiz olursa kilitli kalmayalim diye: /cache reboot'lar arasinda
# yasayan bir sayac tutar. Android acilip kalirsa bir daha buraya gelinmez;
# geri gelinirse (boot basarisiz) sayac artar. Esikten sonra otomatik reboot
# durdurulur ve TWRP adb icin acik kalir.
COUNT_FILE="$CACHE/.autoreboot_attempts"
LAST_FILE="$CACHE/.autoreboot_last"
MAX_ATTEMPTS=3
REBOOT_WINDOW=180

log() {
    echo "[autoreboot] $*" >> "$LOG" 2>/dev/null
    echo "[autoreboot] $*" >> "$RECOVERY_LOG" 2>/dev/null
}

read_count() {
    c=$(cat "$COUNT_FILE" 2>/dev/null | tr -dc '0-9')
    [ -z "$c" ] && c=0
    echo "$c"
}

record_attempt() {
    now=$(date +%s 2>/dev/null | tr -dc '0-9')
    [ -z "$now" ] && now=0
    last=$(cat "$LAST_FILE" 2>/dev/null | tr -dc '0-9')
    [ -z "$last" ] && last=0
    count=$(read_count)
    if [ "$last" -gt 0 ] && [ "$now" -gt 0 ]; then
        delta=$((now - last))
        if [ "$delta" -gt "$REBOOT_WINDOW" ]; then
            log "sayac sifirlandi (son deneme ${delta}s once, pencere ${REBOOT_WINDOW}s)"
            count=0
        fi
    fi
    count=$((count + 1))
    mkdir -p "$CACHE" 2>/dev/null
    echo "$count" > "$COUNT_FILE" 2>/dev/null
    echo "$now" > "$LAST_FILE" 2>/dev/null
    log "boot denemesi sayaci: $count/$MAX_ATTEMPTS"
    echo "$count"
}

clear_attempts() {
    rm -f "$COUNT_FILE" "$LAST_FILE" 2>/dev/null
    log "boot deneme sayaci temizlendi"
}

clear_bcb() {
    MISC=""
    for p in /dev/block/by-name/misc \
             /dev/block/bootdevice/by-name/misc \
             /dev/block/platform/soc/*/by-name/misc; do
        if [ -b "$p" ]; then
            MISC="$p"
            break
        fi
    done
    if [ -n "$MISC" ]; then
        if dd if=/dev/zero of="$MISC" bs=4096 count=1 2>/dev/null; then
            log "BCB sifirlandi: $MISC"
        else
            log "UYARI: BCB yazilamadi: $MISC"
        fi
    else
        log "UYARI: misc bolumu bulunamadi"
    fi
    rm -f /cache/recovery/command 2>/dev/null
    sync
}

# --- Watcher yonetimi -------------------------------------------------------
# Her arka plan alt surecinin PID'si WATCHFILE'a yazilir. Iptal ve cikis
# yollarinda hepsi once TERM, sonra KILL alir; boylece #9'daki "cancel
# watcher'lari birakiyor" durumu olusmaz.

track() {
    # $1: baslatilacak komut (alt kabuk), kalanlar: arguman yok
    echo $! >> "$WATCHFILE"
}

stop_watchers() {
    : > "$STOP" 2>/dev/null
    [ -f "$WATCHFILE" ] || return 0
    pids=$(cat "$WATCHFILE" 2>/dev/null)
    [ -n "$pids" ] || { rm -f "$WATCHFILE"; return 0; }
    for p in $pids; do
        kill -TERM "$p" 2>/dev/null
    done
    i=0
    while [ "$i" -lt 30 ]; do
        alive=0
        for p in $pids; do
            kill -0 "$p" 2>/dev/null && alive=1
        done
        [ "$alive" -eq 0 ] && break
        sleep 0.1
        i=$((i + 1))
    done
    for p in $pids; do
        kill -KILL "$p" 2>/dev/null
    done
    rm -f "$WATCHFILE"
}

# --- TWRP islem durumu ------------------------------------------------------
# TWRP, islem basinda "operation_start", sonunda "operation_end" yazar.
# Eslesmemis bir start varsa islem hala suruyordur.
operation_running() {
    [ -s "$RECOVERY_LOG" ] || return 1
    busy=$(awk '/operation_start/ { s = NR } /operation_end/ { e = NR } END { print (s > e) ? 1 : 0 }' \
        "$RECOVERY_LOG" 2>/dev/null)
    [ "$busy" = "1" ]
}

# Islem surerken bekle. Sure sinirini asarsa reboot etmeden cik.
wait_until_idle() {
    waited=0
    while operation_running; do
        if [ "$waited" -ge "$OP_WAIT" ]; then
            log "UYARI: islem ${OP_WAIT}s icinde bitmedi, reboot edilmedi"
            return 1
        fi
        sleep 1
        waited=$((waited + 1))
    done
    return 0
}

# --- Elle iptal: "autoreboot.sh cancel" -------------------------------------
case "$1" in
    cancel | stop | iptal)
        # Stop the watcher children first. They exit on STOP; killing the
        # parent alone would leave them running forever.
        stop_watchers
        : > "$TMP/ready" 2>/dev/null
        log "manuel iptal istendi (adb/shell)"
        if [ -f "$PIDFILE" ]; then
            old=$(cat "$PIDFILE" 2>/dev/null)
            # PID reuse is real: only kill the PID if it is still this script.
            if [ -n "$old" ] && grep -qa 'autoreboot' "/proc/$old/cmdline" 2>/dev/null; then
                kill -TERM "$old" 2>/dev/null
                log "calisan surec olduruldu (pid=$old)"
            else
                log "PID $old autoreboot degil veya yok; oldurulmedi"
            fi
        fi
        rm -f "$PIDFILE" 2>/dev/null
        echo "autoreboot: iptal edildi"
        exit 0
        ;;
esac

echo "$$" > "$PIDFILE" 2>/dev/null
rm -f "$WATCHFILE" 2>/dev/null
trap 'stop_watchers' EXIT INT TERM HUP
log "basladi (pid $$), bekleme suresi ${DELAY}sn"

# ---------------------------------------------------------------------------
# 1) TWRP arayuzunun acilmasini bekle (recovery.log olusana kadar, en fazla 60 sn)
# ---------------------------------------------------------------------------
i=0
while [ ! -s "$RECOVERY_LOG" ]; do
    i=$((i + 1))
    [ "$i" -ge 120 ] && break
    sleep 0.5
done
log "recovery.log hazir (tur=$i)"
sleep 2

# ---------------------------------------------------------------------------
# 2) Elle iptal isareti
# ---------------------------------------------------------------------------
# Hazir isaretleri: adb'den "ready" yazilmis mi?
for f in "$TMP/ready" "$TMP/-ready" "$TMP/no-autoreboot" "$CACHE/.no-autoreboot"; do
    if [ -e "$f" ]; then
        log "IPTAL: hazir isareti bulundu -> $f"
        clear_attempts
        exit 0
    fi
done

# ---------------------------------------------------------------------------
# 3) DELAY saniye boyunca girdi bekle
#    input_event yapisi 64-bit'te 24 bayt: time(16) + type(2) + code(2) + value(4)
#    type == 1 (EV_KEY)  -> dokunmatik dokunusu, ses/power tusu
#    type == 2 (EV_REL)  -> USB fare hareketi
#    Sadece bunlar iptal sebebi; EV_ABS (ham eksen) spam'i sayilmaz.
# ---------------------------------------------------------------------------
: > "$HIT" 2>/dev/null
rm -f "$STOP" 2>/dev/null

devs=0
for d in /dev/input/event*; do
    [ -e "$d" ] || continue
    devs=$((devs + 1))
    (
        while [ ! -e "$STOP" ]; do
            t=$(timeout 1 dd if="$d" bs=24 count=1 2>/dev/null \
                | od -An -tu2 -j16 -N2 2>/dev/null \
                | tr -d ' \n')
            case "$t" in
                1|2) echo "$d (type=$t)" >> "$HIT"; exit 0 ;;
            esac
        done
    ) &
    track
done

# USB tarafi: karsi tarafta bir host (PC veya Termux) varsa da iptal say.
# /sys/class/udc/<udc>/state "configured" ise konfigurasyon uygulanmis
# demektir; yani biri baglanmis ve adb kullaniyor. Bu durumda geri sayim
# sonunda reboot etmek baglantiyi oldurur, o yuzden iptal.
(
    while [ ! -e "$STOP" ]; do
        if grep -qs configured /sys/class/udc/*/state 2>/dev/null; then
            echo "usb-configured" >> "$HIT"
            exit 0
        fi
        sleep 1
    done
) &
track

# adb/shell tarafindan "ready" isareti dusulmus mu?
# adb shell touch /tmp/ready   veya   adb shell touch /tmp/-ready
(
    while [ ! -e "$STOP" ]; do
        for f in "$TMP/ready" "$TMP/-ready" "$TMP/no-autoreboot" "$CACHE/.no-autoreboot"; do
            if [ -e "$f" ]; then
                echo "isaret:$f" >> "$HIT"
                exit 0
            fi
        done
        sleep 0.5
    done
) &
track

# TWRP islem durumu: yedek/restore/zip kurulumu sirasinda geri sayim
# isaretlenir, boylece islem bitmeden reboot edilmez.
(
    while [ ! -e "$STOP" ]; do
        if operation_running; then
            echo "twrp-islemi" >> "$HIT"
            exit 0
        fi
        sleep 1
    done
) &
track

# TWRP'de bir ayar degisirse (kullanici menuyu kullaniyor) iptal.
# /data/.twrps TWRP'nin ayarlari; dokunmatik calisiyorsa zaten geri sayima
# gerek yok, o yuzden degisikligi iptal sayiyoruz.
if [ -f /data/.twrps ]; then
    base=$(ls -l /data/.twrps 2>/dev/null | awk '{print $6"_"$7"_"$8}')
    (
        while [ ! -e "$STOP" ]; do
            now=$(ls -l /data/.twrps 2>/dev/null | awk '{print $6"_"$7"_"$8}')
            if [ -n "$now" ] && [ "$now" != "$base" ]; then
                echo "twrp-ayari-degisti" >> "$HIT"
                exit 0
            fi
            sleep 1
        done
    ) &
    track
fi

log "$devs girdi aygiti dinleniyor, ${DELAY}sn"
sleep "$DELAY"

# Geri sayim bitti: watcher'lari kapat, sonucu oku.
stop_watchers
rm -f "$WATCHFILE" 2>/dev/null

if [ -s "$HIT" ]; then
    if grep -q 'twrp-islemi' "$HIT" 2>/dev/null; then
        log "TWRP islemi algilandi, islem bitene kadar bekleniyor (en fazla ${OP_WAIT}s)"
        if ! wait_until_idle; then
            log "IPTAL: islem suruyor, reboot edilmedi"
            clear_attempts
            exit 0
        fi
        log "islem bitti, yeniden kontrol ediliyor"
    else
        log "IPTAL: girdi algilandi -> $(tr '\n' ' ' < "$HIT")"
        clear_attempts
        exit 0
    fi
fi

if operation_running; then
    log "IPTAL: TWRP islemi suruyor, reboot edilmedi"
    clear_attempts
    exit 0
fi

log "girdi gelmedi, sisteme yeniden baslatiliyor"

# --- Fallback: ust uste boot basarisizsa donguyu kir -------------------------
# Android bir kez acilip kalsa buraya tekrar gelmeyiz. Birkac saniye icinde
# yine TWRP'ye dusuyorsak boot tutmuyor demektir: belli sayidan sonra reboot
# etmeyi birakir, TWRP'yi adb icin acik tutariz.
attempts=$(record_attempt)
if [ "$attempts" -ge "$MAX_ATTEMPTS" ]; then
    log "UYARI: $attempts. hizli boot hatasi -> otomatik reboot DURDURULDU"
    log "BCB temizleniyor, TWRP acik kaliyor (adb icin)"
    clear_bcb
    clear_attempts
    exit 0
fi

# ---------------------------------------------------------------------------
# 4) Bootloader Control Block'u temizle (misc ilk 4096 bayt)
#    Boylece bootloader "recovery'ye ac" komutunu okumaz.
# ---------------------------------------------------------------------------
MISC=""
for p in /dev/block/by-name/misc \
         /dev/block/bootdevice/by-name/misc \
         /dev/block/platform/soc/*/by-name/misc; do
    if [ -b "$p" ]; then
        MISC="$p"
        break
    fi
done

if [ -n "$MISC" ]; then
    if dd if=/dev/zero of="$MISC" bs=4096 count=1 2>/dev/null; then
        log "BCB sifirlandi: $MISC"
    else
        log "UYARI: BCB yazilamadi: $MISC"
    fi
else
    log "UYARI: misc bolumu bulunamadi, sadece reboot"
fi

# TWRP'nin komut kuyrugu da temizlensin; yoksa bir sonraki aciliste
# "boot-recovery" bayragini geri yazabilir.
if [ -f /cache/recovery/command ]; then
    rm -f /cache/recovery/command 2>/dev/null
    log "/cache/recovery/command silindi"
fi

sync
sleep 1

# Son kontrol: BCB temizligi sirasinda bir islem basladiysa reboot etme.
if operation_running; then
    log "IPTAL: reboot oncesi islem basladi, cihaz acik birakildi"
    clear_attempts
    exit 0
fi

# ---------------------------------------------------------------------------
# 5) Yeniden baslat.
#    ONEMLI: once DOGRUDAN reboot. misc zaten sifirlandigi icin bootloader
#    baska care bulamaz ve Android'i acar. 'twrp reboot' ancak bu olmazsa
#    denenir, cunku TWRP kendi BCB'sini yeniden yazma riski tasir.
# ---------------------------------------------------------------------------
log "dogrudan reboot (misc temiz, TWRP bayragi yok)"
sync
$REBOOT_CMD

# Test kancasi: komut degistirildiyse yedek reboot yollarini denemeyin.
if [ -n "${AUTOREBOT_REBOOT:-}" ]; then
    log "reboot komutu (test) bitti"
    exit 0
fi

sleep 5
log "twrp reboot (yedek yol)"
timeout 10 twrp reboot >> "$LOG" 2>&1
log "twrp reboot bitti (cikis=$?)"

sleep 5
log "reboot -f (son care)"
reboot -f 2>/dev/null
