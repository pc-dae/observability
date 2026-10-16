export top_level=$(git rev-parse --show-toplevel)

function add_to_path() {
    new_path="${1:-}"
    if [ -z "${new_path}" ]; then
        echo "no path provided"
        return 1
    fi

    if { ${top_level}/bin/show-path.sh | grep -q "^${new_path}$"; }; then
        return
    fi
    PATH="${new_path}:$PATH"
}

if [ -f $top_level/bin/lib.sh ]; then
    source $top_level/bin/lib.sh
    add_to_path ${top_level}/bin
fi
export VAULT_ADDR=https://vault.tpc.dae.org
export VAULT_NAMESPACE=151tpcobserv1
