#!/usr/bin/env bash
# HP OmniBook X 14 (14-ks000, board 8F22, RTX Spark N1X) only: keep the SoC PL1 power limit at ~80 W.
#
# HP firmware lowers PL1 from ~80 W to 45 W at 0.1 W/s under sustained load, so the GPU drops from ~1,800 to
# ~1,100 MHz (NVIDIA/open-gpu-kernel-modules#1521). spark-pl1d re-sends the performance thermal profile through a
# small SSDT loaded with acpi_configfs whenever PL1 falls below 76 W, and pauses at SoC >= 95 °C.
# Tested on BIOS F.05. It reads /dev/mem and loads ACPI tables as root — read spark-tps.asl and spark-pl1d first.
set -euo pipefail
DIR=$(cd "$(dirname "$0")" && pwd)

product=$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)
board=$(cat /sys/class/dmi/id/board_name 2>/dev/null || true)
if [[ "$product" != *"OmniBook X Laptop 14-ks"* || "$board" != "8F22" ]]; then
  echo "This is for the HP OmniBook X 14-ks (board 8F22) only; found '$product' / '$board'." >&2
  exit 1
fi
command -v iasl >/dev/null || { echo "iasl is missing: sudo pacman -S acpica" >&2; exit 1; }
grep -q '^CONFIG_ACPI_CONFIGFS=[ym]' <(zcat /proc/config.gz 2>/dev/null || cat "/boot/config-$(uname -r)") \
  || { echo "kernel lacks CONFIG_ACPI_CONFIGFS" >&2; exit 1; }

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
iasl -p "$tmp/spark-tps" "$DIR/spark-tps.asl" >/dev/null
sudo install -D -m644 "$tmp/spark-tps.aml" /usr/local/lib/spark/spark-tps.aml
sudo install -m755 "$DIR/spark-pl1d" /usr/local/sbin/spark-pl1d
sed -e "s#@HOME@#$HOME#g" "$DIR/spark-pl1d.service.in" | sudo tee /etc/systemd/system/spark-pl1d.service >/dev/null
sudo systemctl daemon-reload
sudo systemctl enable --now spark-pl1d
echo "Done. Status: cat /run/spark-pl1.json  ·  dashboard Overview → 'GPU full power' switch."
