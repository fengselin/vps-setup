#!/usr/bin/env bash
set -Eeuo pipefail

API='https://api005.dnshe.com/index.php?m=domain_hub'

: "${DNSHE_KEY:?请先执行：export DNSHE_KEY='你的API Key'}"
: "${DNSHE_SECRET:?请先执行：export DNSHE_SECRET='你的API Secret'}"

for cmd in curl jq; do
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "缺少命令：$cmd" >&2
    exit 1
  }
done

api_get() {
  local endpoint="$1" action="$2"
  shift 2

  curl -sS -G "$API" \
    -H "X-API-Key: $DNSHE_KEY" \
    -H "X-API-Secret: $DNSHE_SECRET" \
    --data-urlencode "endpoint=$endpoint" \
    --data-urlencode "action=$action" \
    "$@"
}

api_post() {
  local endpoint="$1" action="$2" payload="$3"

  curl -sS -X POST "$API&endpoint=$endpoint&action=$action" \
    -H "X-API-Key: $DNSHE_KEY" \
    -H "X-API-Secret: $DNSHE_SECRET" \
    -H "Content-Type: application/json" \
    --data "$payload"
}

success_or_error() {
  local result="$1"

  if jq -e '.success == true' >/dev/null 2>&1 <<<"$result"; then
    return 0
  fi

  echo "API 请求失败：" >&2
  jq . <<<"$result" >&2
  return 1
}

confirm() {
  local answer
  read -r -p "确认执行？输入 yes 继续： " answer
  [[ "$answer" == "yes" ]]
}

list_domains() {
  local result

  result="$(api_get subdomains list \
    --data-urlencode "per_page=500" \
    --data-urlencode "sort_by=subdomain" \
    --data-urlencode "sort_dir=asc")"

  success_or_error "$result" || return

  echo
  printf '%-16s %-28s %-14s %s\n' "ID" "域名" "状态" "到期时间"
  printf '%-16s %-28s %-14s %s\n' \
    "----------------" "----------------------------" "--------------" "-------------------"

  jq -r '
    .subdomains[] |
    [
      (.id | tostring),
      .full_domain,
      .status,
      (if .never_expires == 1 then "永久" else (.expires_at // "-") end)
    ] | @tsv
  ' <<<"$result" |
  while IFS=$'\t' read -r id domain status expires; do
    printf '%-16s %-28s %-14s %s\n' "$id" "$domain" "$status" "$expires"
  done
  echo
}

domain_details() {
  local subdomain_id="$1" result

  result="$(api_get subdomains get \
    --data-urlencode "subdomain_id=$subdomain_id")"

  success_or_error "$result" || return
  jq . <<<"$result"
}

list_records() {
  local subdomain_id="$1" result

  result="$(api_get dns_records list \
    --data-urlencode "subdomain_id=$subdomain_id")"

  success_or_error "$result" || return

  echo
  printf '%-16s %-28s %-8s %-44s %-8s %s\n' \
    "ID" "名称" "类型" "记录值" "TTL" "优先级"
  printf '%-16s %-28s %-8s %-44s %-8s %s\n' \
    "----------------" "----------------------------" "--------" \
    "--------------------------------------------" "--------" "--------"

  jq -r '
    .records[]? |
    [
      (.id | tostring),
      (.name // "@"),
      .type,
      .content,
      (.ttl // "-" | tostring),
      (.priority // "-" | tostring)
    ] | @tsv
  ' <<<"$result" |
  while IFS=$'\t' read -r id name type content ttl priority; do
    printf '%-16s %-28s %-8s %-44s %-8s %s\n' \
      "$id" "$name" "$type" "$content" "$ttl" "$priority"
  done
  echo
}

get_record() {
  local subdomain_id="$1" record_id="$2" result

  result="$(api_get dns_records list \
    --data-urlencode "subdomain_id=$subdomain_id")"

  jq -c --argjson id "$record_id" \
    '.records[]? | select(.id == $id)' <<<"$result" | head -n1
}

create_record() {
  local subdomain_id="$1"
  local type name content ttl priority payload result

  read -r -p "记录类型（A/AAAA/CNAME/MX/TXT/NS/SRV/CAA）： " type
  read -r -p "名称（@=根记录；直接回车=@）： " name
  read -r -p "记录值： " content
  read -r -p "TTL（默认 600）： " ttl
  read -r -p "优先级（仅 MX/SRV，可留空）： " priority

  type="${type^^}"
  name="${name:-@}"
  ttl="${ttl:-600}"

  [[ -n "$type" && -n "$content" ]] || {
    echo "记录类型和记录值不能为空。" >&2
    return 1
  }

  payload="$(
    jq -n \
      --argjson subdomain_id "$subdomain_id" \
      --arg type "$type" \
      --arg name "$name" \
      --arg content "$content" \
      --argjson ttl "$ttl" \
      --arg priority "$priority" \
      '{
        subdomain_id: $subdomain_id,
        type: $type,
        name: $name,
        content: $content,
        ttl: $ttl
      }
      + (if $priority == "" then {} else {priority: ($priority | tonumber)} end)'
  )"

  echo
  echo "将新增："
  jq . <<<"$payload"

  confirm || {
    echo "已取消。"
    return
  }

  result="$(api_post dns_records create "$payload")"
  jq . <<<"$result"
  success_or_error "$result" || return

  sleep 1
  list_records "$subdomain_id"
}

update_record() {
  local subdomain_id="$1" record_id="$2"
  local record old_content content payload result

  record="$(get_record "$subdomain_id" "$record_id")"

  [[ -n "$record" ]] || {
    echo "未找到记录 ID：$record_id" >&2
    return 1
  }

  echo
  echo "当前记录："
  jq . <<<"$record"

  old_content="$(jq -r '.content' <<<"$record")"

  echo
  read -r -p "新的记录值 [$old_content]： " content
  content="${content:-$old_content}"

  payload="$(
    jq -n \
      --argjson id "$record_id" \
      --arg content "$content" \
      '{id: $id, content: $content}'
  )"

  echo
  echo "将更新为："
  jq . <<<"$payload"

  confirm || {
    echo "已取消。"
    return
  }

  result="$(api_post dns_records update "$payload")"
  jq . <<<"$result"
  success_or_error "$result" || return

  sleep 1
  echo
  echo "更新后的记录："
  list_records "$subdomain_id"
}

delete_record() {
  local subdomain_id="$1" record_id="$2"
  local record payload result

  record="$(get_record "$subdomain_id" "$record_id")"

  [[ -n "$record" ]] || {
    echo "未找到记录 ID：$record_id" >&2
    return 1
  }

  echo
  echo "将永久删除："
  jq . <<<"$record"

  confirm || {
    echo "已取消。"
    return
  }

  payload="$(jq -n --argjson id "$record_id" '{id: $id}')"

  result="$(api_post dns_records delete "$payload")"
  jq . <<<"$result"
  success_or_error "$result" || return

  sleep 1
  echo
  echo "删除后的记录列表："
  list_records "$subdomain_id"
}

renew_domain() {
  local subdomain_id="$1"
  local detail domain expires never_expires payload result

  detail="$(api_get subdomains get \
    --data-urlencode "subdomain_id=$subdomain_id")"

  success_or_error "$detail" || return

  domain="$(jq -r '.subdomain.full_domain' <<<"$detail")"
  expires="$(jq -r '.subdomain.expires_at // "-"' <<<"$detail")"
  never_expires="$(jq -r '.subdomain.never_expires // 0' <<<"$detail")"

  echo
  echo "域名：$domain"
  echo "当前到期时间：$expires"

  if [[ "$never_expires" == "1" ]]; then
    echo "该域名为永久域名，无需续期。"
    return
  fi

  echo
  echo "注意：DNSHE 续期可能扣除账户余额。"
  confirm || {
    echo "已取消。"
    return
  }

  payload="$(jq -n \
    --argjson subdomain_id "$subdomain_id" \
    '{subdomain_id: $subdomain_id}')"

  result="$(api_post subdomains renew "$payload")"
  jq . <<<"$result"
  success_or_error "$result" || return

  echo
  echo "续期后的详情："
  domain_details "$subdomain_id"
}

records_menu() {
  local subdomain_id="$1" choice record_id

  while true; do
    echo
    echo "===== DNS 记录管理（域名 ID: $subdomain_id）====="
    echo "1) 列出 DNS 记录"
    echo "2) 新增 DNS 记录"
    echo "3) 更新 DNS 记录值"
    echo "4) 删除 DNS 记录"
    echo "0) 返回主菜单"
    read -r -p "选择： " choice

    case "$choice" in
      1)
        list_records "$subdomain_id"
        ;;
      2)
        create_record "$subdomain_id"
        ;;
      3)
        list_records "$subdomain_id"
        read -r -p "输入要更新的记录 ID： " record_id
        [[ -n "$record_id" ]] && update_record "$subdomain_id" "$record_id"
        ;;
      4)
        list_records "$subdomain_id"
        read -r -p "输入要删除的记录 ID： " record_id
        [[ -n "$record_id" ]] && delete_record "$subdomain_id" "$record_id"
        ;;
      0)
        return
        ;;
      *)
        echo "无效选择。"
        ;;
    esac
  done
}

while true; do
  echo
  echo "========== DNSHE 管理 =========="
  echo "1) 列出所有域名"
  echo "2) 查看域名详情（原始 JSON）"
  echo "3) 管理某域名的 DNS 记录"
  echo "4) 续期域名"
  echo "0) 退出"
  read -r -p "选择： " choice

  case "$choice" in
    1)
      list_domains
      ;;
    2)
      read -r -p "输入域名 ID： " subdomain_id
      [[ -n "$subdomain_id" ]] && domain_details "$subdomain_id"
      ;;
    3)
      list_domains
      read -r -p "输入要管理的域名 ID： " subdomain_id
      [[ -n "$subdomain_id" ]] && records_menu "$subdomain_id"
      ;;
    4)
      list_domains
      read -r -p "输入要续期的域名 ID： " subdomain_id
      [[ -n "$subdomain_id" ]] && renew_domain "$subdomain_id"
      ;;
    0)
      exit 0
      ;;
    *)
      echo "无效选择。"
      ;;
  esac
done
