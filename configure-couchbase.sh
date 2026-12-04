#!/bin/bash
# Used as the docker-compose healthcheck: it is re-run by Docker until it exits 0.
# No `set -e` on purpose: cluster-init / bucket-create error harmlessly when re-run
# on an already-initialised node, and init.sql is idempotent (UPSERT / IF NOT EXISTS).

QUERY_URL="localhost:8093/query/service"
AUTH="Administrator:password"

# Runs a N1QL statement through the REST endpoint and succeeds only on "status": "success".
n1ql_ok() {
  curl -s -u "$AUTH" "$QUERY_URL" --data-urlencode "statement=$1" | grep -q '"status": *"success"'
}

# Returns success when the given document id is found with a non-empty result.
doc_exists() {
  curl -s -u "$AUTH" "$QUERY_URL" --data-urlencode "statement=$1" | grep -q '"resultCount": *1'
}

# Polls a statement until it succeeds, up to $2 seconds.
wait_for() {
  local statement="$1" timeout="${2:-120}" i=0
  until n1ql_ok "$statement"; do
    i=$((i + 1))
    if [ "$i" -ge "$timeout" ]; then
      echo "Timed out waiting for: $statement" >&2
      return 1
    fi
    sleep 1
  done
}

bash -c 'while [[ "$(curl -s -o /dev/null -w ''%{http_code}'' localhost:8091/pools)" != "200" ]]; do sleep 1; done'

couchbase-cli cluster-init -c localhost \
--cluster-username Administrator \
--cluster-password password \
--services data,query,index \
--cluster-ramsize 512 \
--cluster-index-ramsize 256

couchbase-cli bucket-create -c localhost \
-u Administrator \
-p password \
--bucket kestra \
--bucket-type couchbase \
--bucket-ramsize 100

couchbase-cli collection-manage -c localhost \
-u Administrator \
-p password \
--bucket kestra \
--create-scope some-scope

couchbase-cli collection-manage -c localhost \
-u Administrator \
-p password \
--bucket kestra \
--create-collection some-scope.some-collection

bash -c 'while [[ "$(curl -s -o /dev/null -w ''%{http_code}'' localhost:8093/query)" != "400" ]]; do sleep 1; done'

# The query service being up does not mean the freshly created bucket/collection is queryable yet.
wait_for 'SELECT RAW 1 FROM system:keyspaces WHERE `name` = "kestra"' 120 || exit 1
wait_for 'SELECT RAW META().id FROM kestra USE KEYS "a-doc"' 120 || exit 1
wait_for 'SELECT RAW META().id FROM kestra.`some-scope`.`some-collection` USE KEYS "a-scoped-collection-doc"' 120 || exit 1

cbq -e localhost:8093 -c "$AUTH" -f "$1"

# cbq exits 0 even when a statement fails: verify the seed documents really exist.
doc_exists 'SELECT RAW META().id FROM kestra USE KEYS "a-doc"' || { echo "Seed doc a-doc missing" >&2; exit 1; }
doc_exists 'SELECT RAW META().id FROM kestra.`some-scope`.`some-collection` USE KEYS "a-scoped-collection-doc"' || { echo "Seed doc a-scoped-collection-doc missing" >&2; exit 1; }
