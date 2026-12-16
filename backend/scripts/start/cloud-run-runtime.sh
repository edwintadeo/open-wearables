# Sourced by the two Cloud Run background entrypoints before starting any child.
if [[ $UID != 10001 || $EUID != 10001 || $(id -G) != 10001 ]]; then
    echo "Refusing unexpected Cloud Run identity" >&2
    exit 1
fi
umask 077
if [[ $HOME != /home/ow || ! -w $HOME || -w /root_project || -w /opt/venv ]]; then
    echo "Unexpected Cloud Run directory permissions" >&2
    exit 1
fi
echo "Cloud Run $1 uid=$EUID gid=$(id -g)"

# The TCP startup probe needs a listener, never access to temporary files.
python -m http.server "${PORT:-8080}" --bind 0.0.0.0 --directory /opt/ow-health &
HEALTH_PID=$!
trap 'kill "$HEALTH_PID" 2>/dev/null || true' EXIT
