#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
case "${1:-}" in
  --unsigned) exec zsh scripts/build-duplex.sh unsigned ;;
  "") exec zsh scripts/build-duplex.sh unsigned ;;
  --sign) exec zsh scripts/build-duplex.sh all ;;
  *) print 'Usage: scripts/build-local.sh [--unsigned|--sign]'; exit 2 ;;
esac
