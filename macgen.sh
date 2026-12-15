function generateMacAddress() {
    #toupper "Mac Address: 00:11:32:$(randomhex):$(randomhex):$(randomhex)"
    macprefixmodels="DS923+ DS925+ DS1522+ HD6500 RS2423RP+ RS4021xs+ SA3410"
    if echo ${macprefixmodels} | grep -qw ${1}; then
        # DS1522xs+ and DS923+ Mac starts with 90:09:D0
        printf '90:09:D0:%02X:%02X:%02X' $((RANDOM % 256)) $((RANDOM % 256)) $((RANDOM % 256))
    else
        printf '00:11:32:%02X:%02X:%02X' $((RANDOM % 256)) $((RANDOM % 256)) $((RANDOM % 256))
    fi    

}

[ "${1}" == "realmac" ] && let keepmac=1 || let keepmac=0

    mac="$(generateMacAddress "${3}")"

    #echo "Mac Address = $mac "
    #[ $keepmac -eq 1 ] && echo "Real Mac Address : $realmac"
    #[ $keepmac -eq 1 ] && echo "Notice : realmac option is requested, real mac will be used"

if [ $keepmac -eq 1 ]; then
    realmac=$(ifconfig "${2}" 2>/dev/null | head -1 | awk '{print $NF}')
    macaddress=$(printf '%s' "$realmac" | tr -d ':')
else
    macaddress=$(printf '%s' "$mac" | tr -d ':')
fi

echo "$macaddress"
