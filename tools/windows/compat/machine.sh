#!/usr/bin/env bash
# machine.sh <10e|11e>: a fresh Windows desktop in a virtual machine; its
# installation image comes from Microsoft. Waits for guest.ps1 to finish.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
ls -l /dev/kvm; nproc; free -g | head -2
# Room for Windows: tools of the runner that nothing here uses.
sudo rm -rf /usr/share/dotnet /usr/local/lib/android /opt/ghc /opt/hostedtoolcache/CodeQL || true
df -h / /mnt 2>/dev/null || true
mkdir -p oem shared/result; cp tools/windows/compat/guest/* oem/; unix2dos -q oem/install.bat 2>/dev/null || sed -i 's/$/\r/' oem/install.bat
# PowerShell 5 reads a script without a mark as the local code page.
printf '\xEF\xBB\xBF' | cat - tools/windows/compat/guest/guest.ps1 > oem/guest.ps1
chmod -R a+rwX shared
disk=/mnt/windows; sudo mkdir -p $disk
# v6.06, by its digest.
image=dockurr/windows@sha256:59f8bed19cfd49cf1701debe34f9df6311e61a4e2ae68aa9f41206e2184e31cc
docker run -d --name windows -e VERSION="$1" -e RAM_SIZE=9G -e CPU_CORES="$(nproc)" -e DISK_SIZE=48G \
  -e USERNAME=fyona -e PASSWORD=fyona --device=/dev/kvm --device=/dev/net/tun --cap-add NET_ADMIN \
  -v $disk:/storage -v "$PWD/oem:/oem" -v "$PWD/shared:/shared" --stop-timeout 60 "$image" >/dev/null
pip install -q vncdotool >/dev/null 2>&1 || true
ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' windows)
shown=0; n=0; begin=$SECONDS
while [ ! -e shared/result/FINISHED ]; do
  sleep 20; n=$((n + 1))
  if [ -f shared/result/result.txt ]; then
    total=$(wc -l < shared/result/result.txt); [ "$total" -gt "$shown" ] && sed -n "$((shown + 1)),${total}p" shared/result/result.txt; shown=$total
  elif [ $((n % 9)) = 0 ]; then
    echo "… $(((SECONDS - begin) / 60)) min: $(docker logs --tail 1 windows 2>&1 | tr -d '\r' | cut -c1-160)"
    timeout 20 vncdo -s "$ip::5900" capture shared/result/machine.png >/dev/null 2>&1 || true
  fi
  [ "$(docker inspect -f '{{.State.Running}}' windows)" = true ] || { echo 'the machine stopped'; docker logs --tail 40 windows; exit 1; }
  # Nothing from Windows itself after an hour: it did not install.
  if [ ! -f shared/result/result.txt ] && [ $((SECONDS - begin)) -gt 3600 ]; then docker logs --tail 40 windows; exit 1; fi
  if [ $((SECONDS - begin)) -gt 9600 ]; then
    echo 'out of time'; timeout 20 vncdo -s "$ip::5900" capture shared/result/machine.png || true; break
  fi
done
sed -n "$((shown + 1)),\$p" shared/result/result.txt
docker rm -f windows >/dev/null
sudo chown -R "$(id -u)" shared/result
grep -q '^END  failed=0' shared/result/result.txt
