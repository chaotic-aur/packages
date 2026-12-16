#!/usr/bin/env bash

_update() {
  local _package="${PACKAGE:-intel-sde}"
  local _pkgver_old _response _url _sha _pkgver_dir _pkgver_new _regex

  printf '%s: Checking for updates...\n' "${_package}"
  _pkgver_old=$(grep -Pom1 '_pkgver:=\S+::\K[\d.-]+' PKGBUILD)

  _response=$(curl -ssf "https://www.intel.com/content/www/us/en/download/684897/intel-software-development-emulator.html")
  _response=$(sed -z 's/[\x0\n]/ /g;s/<[^/]/\n&/g;s/<\/\?span>//g' <<<"${_response:?}")
  _url=$(grep -Pom1 'https://\S+lin.tar.xz(?=")' <<<"${_response:?}" | head -n 1)
  _sha=$(grep -Pom1 'SHA512:\s*\K[a-f0-9]{128}' <<<"${_response:?}" | head -n 1)

  _pkgver_dir=$(grep -Pom1 '/\K[0-9]+(?=/)' <<<"${_url:?}")
  _pkgver_new=$(grep -Pom1 '/sde-external-\K[0-9\.-]+(?=-lin\.tar\.xz)' <<<"${_url:?}")

  if [ "$(vercmp "${_pkgver_new:?}" "${_pkgver_old:?}")" -gt 0 ]; then
    printf '%s: New version found: %s -> %s\n' \
      "${_package}" "${_pkgver_old}" "${_pkgver_new}"

    if curl -Issf "${_url:?}" >/dev/null; then
      _regex=$(printf '/_pkgver:=/c : ${_pkgver:=%s::%s}' "${_pkgver_dir:?}" "${_pkgver_new:?}")
      sed -E -e "${_regex:?}" -e 's&^(pkgrel)=\S+&\1=1&' \
        -e "/sha512sums=\('[a-f0-9]+'\)/c sha512sums=('${_sha:?}')" \
        -i PKGBUILD

      _regex=$(printf '/pkgver = /s&\S+$&%s&' "${_pkgver_new%%-*}")
      sed -E -e "${_regex:?}" -e 's&\b(pkgrel) = \S+$&\1 = 1&' \
        -e "/source = https:/s&\S+\$&${_url:?}&" \
        -e "/sha512sums = [a-f0-9]+$/s&\S+\$&${_sha:?}&" \
        -i .SRCINFO

      printf '%s: Package updated successfully (%s).\n' \
        "${_package}" "${_pkgver_new}"
    else
      printf '%s: ERROR: Unable to verify download URL.\n' "${_package}" >&2
      return 1
    fi
  else
    printf '%s: Already up to date (%s).\n' \
      "${_package}" "${_pkgver_old}"
  fi
}

_update
unset -f _update
