#!/bin/bash
# Version: 2.1.2
set -euo pipefail

# DSM configuration parameters
hosts="${1:-}"
accessToken="${2:-}"
domain="${3:-}"

if [[ -z "$hosts" || -z "$accessToken" || -z "$domain" ]]; then
	echo "911"
	exit 1
fi

# These characters never occur in a valid token and would break the curl config
if [[ "$accessToken" == *[[:cntrl:]\"\\]* ]]; then
	echo "badauth"
	exit 0
fi

# Initialize status variables
changes_made=false
auth_failed=false
server_error=false

# Function to get IP address
get_ip() {
	local ip_type="$1"
	if ! curl -sf --max-time 10 --retry 2 -"$ip_type" https://ip.hetzner.com/; then
		logger -t hetzner-ddns "WARNING: IPv$ip_type lookup failed, skipping IPv$ip_type records" 2>/dev/null || true
	fi
}

# Function to call the Hetzner API, prints the body followed by the HTTP code
# (000 on transport errors). The token is passed via stdin to keep it out of
# curl's command line.
api_request() {
	local response
	if response=$(printf 'header = "Authorization: Bearer %s"\n' "$accessToken" |
		curl -s --max-time 30 --config - -w "%{http_code}" "$@"); then
		printf '%s' "$response"
	else
		printf '000'
	fi
}

# Function to update a DNS RRset
update_rrset() {
	local zone_id="$1"
	local name="$2"
	local type="$3"
	local ip_addr="$4"
	local payload response http_code body

	if ! payload=$(jq -nc --arg value "$ip_addr" '{records: [{value: $value, comment: ""}]}'); then
		server_error=true
		return 0
	fi

	response=$(api_request -X "POST" "https://api.hetzner.cloud/v1/zones/$zone_id/rrsets/$name/$type/actions/set_records" \
		-H "Content-Type: application/json" \
		-d "$payload")
	http_code="${response: -3}"
	body="${response%???}"

	if [[ "$http_code" =~ ^2 ]]; then
		# A 2xx response can still carry a failed action
		if jq -e '.action | .error == null and .status != "error"' <<<"$body" >/dev/null; then
			changes_made=true
		else
			server_error=true
		fi
	elif [[ "$http_code" == "401" || "$http_code" == "403" ]]; then
		auth_failed=true
	else
		server_error=true
	fi
}

# Function to check current IP and update RRset if changed
check_and_update() {
	local zone_id="$1"
	local host="$2"
	local type="$3"
	local new_ip="$4"
	local response http_code body current_ip

	response=$(api_request "https://api.hetzner.cloud/v1/zones/$zone_id/rrsets/$host/$type")
	http_code="${response: -3}"
	body="${response%???}"

	if [[ "$http_code" == "401" || "$http_code" == "403" ]]; then
		auth_failed=true
	elif [[ "$http_code" == "404" ]]; then
		# Record type not configured for this host (e.g. IPv4-only), nothing to update
		return 0
	elif [[ ! "$http_code" =~ ^2 ]]; then
		server_error=true
	else
		if ! current_ip=$(jq -r '.rrset.records[0].value // ""' <<<"$body"); then
			server_error=true
			return 0
		fi
		if [[ -n "$current_ip" && "$current_ip" != "$new_ip" ]]; then
			update_rrset "$zone_id" "$host" "$type" "$new_ip"
		fi
	fi
}

# Get current IP addresses (one failing lookup must not block the other)
ipv4=$(get_ip 4)
ipv6=$(get_ip 6)

if [[ -z "$ipv4" && -z "$ipv6" ]]; then
	echo "911"
	exit 0
fi

# Get zone information
zone_response=$(api_request "https://api.hetzner.cloud/v1/zones")
zone_http_code="${zone_response: -3}"
zone_info="${zone_response%???}"

if [[ "$zone_http_code" == "401" || "$zone_http_code" == "403" ]]; then
	echo "badauth"
	exit 0
elif [[ ! "$zone_http_code" =~ ^2 ]]; then
	echo "911"
	exit 0
fi

if ! zone_id=$(jq -r --arg domain "$domain" '.zones[] | select(.name == $domain) | .id' <<<"$zone_info"); then
	echo "911"
	exit 0
fi

if [[ -z "$zone_id" ]]; then
	echo "badauth"
	exit 0
fi

# Update records for each host
IFS=',' read -ra host_array <<<"$hosts"
for host in "${host_array[@]}"; do
	[[ -n "$ipv4" ]] && check_and_update "$zone_id" "$host" "A" "$ipv4"
	[[ -n "$ipv6" ]] && check_and_update "$zone_id" "$host" "AAAA" "$ipv6"
done

# Final output based on overall results
if $auth_failed; then
	echo "badauth"
	exit 0
elif $server_error; then
	echo "911"
	exit 0
elif $changes_made; then
	echo "good"
else
	echo "nochg"
fi
