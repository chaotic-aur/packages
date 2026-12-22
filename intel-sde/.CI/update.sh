#!/usr/bin/env bash

_update() {
  local _package="${PACKAGE:-intel-sde}"
  local _pkgver_old _response _url _sha _pkgver_dir _pkgver_new _regex

  printf '%s: Checking for updates...\n' "${_package}"
  _pkgver_old=$(
    grep -Eo '_pkgver:=[^:]+::[0-9.-]+' PKGBUILD \
      | sed 's/.*:://'
  )

  _response=$(
    curl -ssf "https://www.intel.com/content/www/us/en/download/684897/intel-software-development-emulator.html" \
      | tr '\n\r' ' ' \
      | sed 's/<[^/]/\n&/g;s/<\/\?span>//g'
  )
  _url=$(
    echo "${_response:?}" \
      | grep -Eo 'https://[^"]+lin\.tar\.xz' \
      | head -n 1
  )
  _sha=$(
    echo "${_response:?}" \
      | grep -Eo 'SHA512:\s*[a-f0-9]{128}' \
      | sed 's/^SHA512:\s*//' \
      | head -n 1
  )

  _pkgver_dir=$(
    echo "${_url:?}" \
      | grep -Eo '/[0-9]+/' \
      | sed 's|^/||;s|/$||'
  )

  _pkgver_new=$(
    echo "${_url:?}" \
      | grep -Eo '/sde-external-[0-9.-]+-lin\.tar\.xz' \
      | sed 's|^/sde-external-||;s|-lin\.tar\.xz$||'
  )

  if [ "$(vercmp "${_pkgver_new:?}" "${_pkgver_old:?}")" -gt 0 ]; then
    printf '%s: New version found: %s -> %s\n' \
      "${_package}" "${_pkgver_old}" "${_pkgver_new}"

    if curl -Issf "${_url:?}" > /dev/null; then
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
