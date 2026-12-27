#!/bin/bash

set -euo pipefail

ELASTICSEARCH_HOST=${ELASTICSEARCH_HOST:-}

setup_local_settings() {
    echo "--- Setting up LocalSettings.php ---"

    echo '$wgNetworkEnvironment = [];' >> LocalSettings.php;
    if [ "$ELASTICSEARCH_HOST" != "" ]; then
        echo "\$wgNetworkEnvironment[ 'ELASTICSEARCH_HOST' ] = '$ELASTICSEARCH_HOST';" >> LocalSettings.php;
    fi
    echo 'if (file_exists( "$IP/LocalSettings.Include.php" )) require_once( "$IP/LocalSettings.Include.php" );' >> LocalSettings.php
    echo 'if (file_exists( "$IP/LocalSettings.TMP.php" )) require_once( "$IP/LocalSettings.TMP.php" );' >> LocalSettings.php

    # Disable search index updates during initial MW setup.
    #
    # Background: CirrusSearch registers its own LinksUpdate hooks (e.g.
    # onLinksUpdateCompleted in Hooks.php) that queue Job\LinksUpdate jobs
    # independently of MW core's SearchUpdate mechanism. These hooks fire during
    # update.php for any page that gets a links-table entry, and lazyPush() the
    # jobs to the job queue — WITHOUT checking $wgDisableSearchUpdate.
    #
    # If those jobs are later processed (e.g. by Ofelia's run-jobs.sh) AFTER
    # initialize_cirrus() has filled the ES index via ForceSearchIndex, they
    # will overwrite/delete the freshly indexed documents, leaving ES empty.
    #
    # The fix requires two things:
    # 1. Set $wgCirrusSearchDisableUpdate=true in addition to $wgDisableSearchUpdate.
    #    CirrusSearch's Job\JobTraits::run() checks this flag and skips the job
    #    entirely (see JobTraits.php: "Skipping job: search updates disabled").
    # 2. Keep TMP active until run-jobs.sh has drained the queue (see call below),
    #    so all CirrusSearch jobs queued by update.php are processed as no-ops.
    #    Only after the queue is empty is TMP removed and initialize_cirrus called,
    #    guaranteeing ForceSearchIndex is the final step that writes to ES.
    if [ "$ELASTICSEARCH_HOST" != "" ]; then
        # shellcheck disable=SC2016
        echo '<?php $wgDisableSearchUpdate = true; $wgCirrusSearchDisableUpdate = true;' > LocalSettings.TMP.php
    fi

    sudo -u www-data php maintenance/update.php --skip-external-dependencies --quick

    # TMP is intentionally NOT deleted here — run-jobs.sh (called next in the
    # main script) must drain the queue while both disable flags are active.

    echo "=== Setting up LocalSettings.php ==="
}

# Removes the temporary settings and ends the job runners that are running now. A long-running runner keeps the settings
# it was started with: one started while the search updates were disabled would take the index jobs and drop them
# without any message. Whatever keeps the runners alive starts fresh ones. Waits for the old ones to be gone, so that
# none of them takes a job that is queued afterwards.
remove_temporary_settings() {
    rm -f LocalSettings.TMP.php
    local pids
    pids=$(pgrep -f '[j]ob-runner\.php' || true)
    [ -n "$pids" ] || return 0
    # shellcheck disable=SC2086
    kill -TERM $pids 2>/dev/null || true
    for _ in $(seq 1 100); do
        # shellcheck disable=SC2086
        kill -0 $pids 2>/dev/null || return 0
        sleep 0.1
    done
    echo "WARNING: job runners started with temporary settings are still running: $pids" >&2
}

CIRRUS_MARKER=${CIRRUS_MARKER:-/data/.cirrus-indexed}

# Exit status of update_search_index_config when CirrusSearch refuses to change an existing index in place.
CIRRUS_INDEX_DRIFT=75

# Name and uuid of every search index except the metastore. A recreated index gets a new uuid.
cirrus_signature() {
    curl -s "http://$ELASTICSEARCH_HOST:9200/_cat/indices?h=index,uuid&s=index" | grep -v '^mw_cirrus_metastore' | tr -s ' ' | tr '\n' ';' || true
}

# Runs UpdateSearchIndexConfig.php with search updates disabled (otherwise wiki_content would be auto-created as a
# plain index instead of an alias, see initialize_cirrus). Extra arguments are passed on.
# Returns the exit status of the script, or CIRRUS_INDEX_DRIFT if it stopped with "cannot correct": an existing index
# differs from the configuration in a way CirrusSearch only changes by rebuilding it (analyzers, shard count, alias
# held by another index), typically after an image update. Any other failure (Elasticsearch trouble) stays a failure.
update_search_index_config() {
    local log rc
    log=$(mktemp)
    # shellcheck disable=SC2016
    echo '<?php $wgDisableSearchUpdate = true; $wgCirrusSearchDisableUpdate = true;' > LocalSettings.TMP.php
    # shellcheck disable=SC2064
    trap "remove_temporary_settings; rm -f '$log'" EXIT
    set +e
    php extensions/Cirrussearch/maintenance/UpdateSearchIndexConfig.php "$@" 2>&1 | tee "$log"
    rc=${PIPESTATUS[0]}
    set -e
    if [ "$rc" -ne 0 ] && grep -q 'cannot correct' "$log"; then
        rc=$CIRRUS_INDEX_DRIFT
    fi
    remove_temporary_settings
    rm -f "$log"
    trap - EXIT
    return "$rc"
}

ensure_cirrus() {
    # Idempotent: runs on every start. Creates missing search indices, rebuilds those that no longer match the
    # configuration and fills them unless the marker says that exactly these indices have been filled completely
    # before. The search index is derived data: the wiki database is the source of truth, so a rebuild is always safe.
    [ "$ELASTICSEARCH_HOST" != "" ] || return 0
    echo "--- Ensuring Cirrus Search indices ---"
    wait_for_elasticsearch
    local rc=0
    update_search_index_config || rc=$?
    if [ "$rc" -eq "$CIRRUS_INDEX_DRIFT" ]; then
        echo "--- Search indices do not match the configuration (e.g. after an update), rebuilding them ---"
        # The indices are about to be dropped: nothing vouches for their content any more.
        rm -f "$CIRRUS_MARKER"
        rc=0
        update_search_index_config --startOver || rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
        echo "UpdateSearchIndexConfig.php failed with exit status $rc" >&2
        return 1
    fi
    signature=$(cirrus_signature)
    if [ -n "$signature" ] && [ "$signature" = "$(cat "$CIRRUS_MARKER" 2>/dev/null || true)" ]; then
        echo "--- Search indices already present and filled ---"
    else
        echo "--- Search indices are new or were not filled completely, filling them ---"
        rm -f "$CIRRUS_MARKER"
        php extensions/Cirrussearch/maintenance/ForceSearchIndex.php --skipLinks --indexOnSkip
        php extensions/Cirrussearch/maintenance/ForceSearchIndex.php --skipParse
        echo "$signature" > "$CIRRUS_MARKER"
    fi
}

initialize_cirrus() {
    if [ "$ELASTICSEARCH_HOST" != "" ]; then
        echo "--- Initializing Cirrus Search ---"
        echo "Waiting for elasticsearch server to be ready..."
        wait_for_elasticsearch
        # Updates must stay disabled while UpdateSearchIndexConfig runs, otherwise
        # wiki_content would be auto-created as a plain index instead of an alias.
        # shellcheck disable=SC2016
        echo '<?php $wgDisableSearchUpdate = true; $wgCirrusSearchDisableUpdate = true;' > LocalSettings.TMP.php
        # Ensure LocalSettings.TMP.php is always removed, even if a command below
        # fails and set -e aborts the script (prevents stale TMP on container restart)
        trap remove_temporary_settings EXIT
        php extensions/Cirrussearch/maintenance/UpdateSearchIndexConfig.php
        # The disable flags must NOT be active for ForceSearchIndex, nor in any job runner
        # afterwards: its writes are queued as ElasticaWrite jobs (unless
        # $wgCirrusSearchWriteIsolateClusters says otherwise), and CirrusSearch skips those
        # jobs while the flags are set, so nothing would be indexed (silent no-op).
        # CirrusSearch REL1_46 and newer additionally abort ForceSearchIndex when
        # $wgCirrusSearchDisableUpdate is true; REL1_43 does not.
        remove_temporary_settings
        php extensions/Cirrussearch/maintenance/ForceSearchIndex.php --skipLinks --indexOnSkip
        php extensions/Cirrussearch/maintenance/ForceSearchIndex.php --skipParse
        cirrus_signature > "$CIRRUS_MARKER"
        trap - EXIT
    fi
}

save_settings() {
    echo "--- Saving LocalSettings for later ---"
    save-wiki-settings.sh
}

# Port 9200 answers long before the shards of existing indices are active again after an Elasticsearch start.
# CirrusSearch maintenance scripts fail with "missing shards" in that window, so wait until all primary shards
# are active (cluster status yellow or green) before using the indices.
wait_for_elasticsearch() {
    wait-for-it.sh -h "$ELASTICSEARCH_HOST" -p 9200 -t 120
    local timeout="${ELASTICSEARCH_READY_TIMEOUT:-120}s"
    if ! curl -fsS -o /dev/null "http://$ELASTICSEARCH_HOST:9200/_cluster/health?wait_for_status=yellow&timeout=$timeout"; then
        echo "Elasticsearch did not reach cluster status yellow in time" >&2
        return 1
    fi
}

restore_settings() {
    restore-wiki-settings.sh
}

# Remove any stale LocalSettings.TMP.php left over from a previous failed initialization
rm -f LocalSettings.TMP.php

if [ -e LocalSettings.php ]; then
    # Case 1: The container has already been started before
    echo ">>> LocalSettings.php exists. Nothing to do."
else
    # Case 2: The container is starting the first time after creation from the image
    echo ">>> LocalSettings.php is missing."

    # Ensure the log folder exists
    mkdir -p /data/log && chown www-data:www-data /data/log

    configure-container.sh

    if [ -e /data/LocalSettings.php ]; then
        # Case 2a: there has already been a running container for this environment
        echo ">>> Settings in /data exist. Taking them."
        restore_settings
    else
        # Case 2a: this is a completely fresh environment which has to be initialized first
        echo ">>> /data/LocalSettings.php missing, too. Need to create one."
        install-mediawiki.sh
        setup_local_settings
        # Drain the job queue while LocalSettings.TMP.php is still active (both
        # $wgDisableSearchUpdate and $wgCirrusSearchDisableUpdate are set), so
        # CirrusSearch jobs queued by update.php are processed as no-ops.
        # Only then remove TMP and run initialize_cirrus, ensuring ForceSearchIndex
        # is the last operation that writes to Elasticsearch.
        run-jobs.sh
        remove_temporary_settings
        initialize_cirrus
        save_settings
    fi
fi

ensure_cirrus
