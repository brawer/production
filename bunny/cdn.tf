# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Sascha Brawer

# CDN layer: one Bunny pull zone per site, each fronting a storage zone.
#
# dandelis.ch was the guinea pig for the brawer.ch migration (issue #6) and
# has since been decommissioned (2026-09-14, DNS-only staging - never a real
# mailbox): brawer.ch is the real live domain now, sharing the same origin
# storage zones (they're domain-independent). Each site is keyed by its
# canonical hostname; the pull zone name is that hostname with dots turned to
# dashes (brawer.ch -> brawer-ch).
#
#   domain      - the DNS domain (key in dns.tf's local.dns_domains) this site's
#                 hostnames belong to. Always the site's own apex or an ancestor
#                 of it; aliases are assumed same-domain (e.g. a "www" prefix).
#   cutover     - false while the domain's registrar still points elsewhere:
#                 pull zone hostnames stay tls_enabled=false/force_ssl=false,
#                 since Bunny's managed-cert issuance fails while the hostname
#                 resolves to the old host. Flip to true after the registrar
#                 nameserver change, then `tofu apply` to issue the certs.
#   origin_zone - storage zone (key in local.storage_zones) serving the site root
#   aliases     - extra hostnames on the pull zone, each 301-redirected to the key
#   data_zone   - optional storage zone served at /data/* (via its own bare pull
#                 zone and an OriginUrl edge rule; see below)
#   data_bandwidth_cap_gib - monthly egress ceiling (GiB) for the bare
#                 "<site>-data" pull zone fronting data_zone; null when
#                 data_zone is null. See bandwidth_cap_gib below for how the cap
#                 behaves.
#   kind        - "hugo" (Hugo static site) or "spa" (client-routed React/Vite
#                 bundle). Selects the content-hashed URL globs for the immutable
#                 cache edge rule (local.immutable_globs), and - spa only, still a
#                 TODO below - a 404 -> /index.html history-fallback rule.
#   bandwidth_cap_gib - monthly egress ceiling for the pull zone (GiB). Bunny
#                 disables the zone once it serves this much in a calendar month
#                 and re-enables it at the boundary; lift a stop by raising the
#                 number (here or in the dashboard). A traffic guard, not a
#                 billing feature - the absolute backstop is the prepaid account
#                 balance with auto-recharge OFF, which no zone can spend past.
#                 brawer.ch (issue #6) uses roughly hugo 25, spa 300, data zone
#                 300 - keeping the sum near EUR 50 even at the $0.03/GB Asia
#                 rate (EU + North America is $0.01/GB; no per-request fees).
locals {
  sites = {
    "brawer.ch" = {
      domain                 = "brawer.ch"
      cutover                = true
      origin_zone            = "brawer-homepage"
      aliases                = ["www.brawer.ch"]
      data_zone              = null
      data_bandwidth_cap_gib = null
      kind                   = "hugo"
      bandwidth_cap_gib      = 25
    }
    "osmviews.brawer.ch" = {
      domain                 = "brawer.ch"
      cutover                = true
      origin_zone            = "osmviews-app"
      aliases                = []
      data_zone              = "osmviews-data-de"
      data_bandwidth_cap_gib = 300
      kind                   = "spa"
      bandwidth_cap_gib      = 300
    }
    "osmdiffs.brawer.ch" = {
      domain                 = "brawer.ch"
      cutover                = true
      origin_zone            = "osmdiffs-app"
      aliases                = []
      data_zone              = "osmdiffs-data-de"
      data_bandwidth_cap_gib = 300
      kind                   = "spa"
      bandwidth_cap_gib      = 300
    }
  }

  # Edge + browser TTL (seconds) for content-hashed build output
  # (immutable_assets, below). 30 days, deliberately without an `immutable`
  # token and not a year: a hashed URL never changes content, so the only cost
  # is one conditional GET per asset per month per browser, while any surprise
  # (a bad glob, a fingerprinting misconfig) heals itself within a month with no
  # purge. Raised from 600 once the preconditions in issue #13 held: both
  # deploy scripts upload assets before HTML, and the globs were checked
  # against live responses. /fonts/* is matched but not hashed - a changed font
  # needs a new file name (brawer/homepage's rename-on-change convention).
  immutable_max_age = 2592000

  # Edge + browser TTL for the projects' dated data files (data_immutable,
  # below - osmviews-<date>.tiff, *.pmtiles, *.cdx.json, ...). Immutable by
  # construction, but kept short on purpose: OverrideCacheTime makes Bunny
  # edge-cache a 404 for the full TTL too, and a dated URL is predictable where
  # a content hash is not. At a long TTL, one request for next week's file
  # before the builder has published it would keep that file a 404 at that
  # edge location long after it exists (issue #13).
  data_immutable_max_age = 600

  # TTL for the one mutable object under /data/: datapackage.json, which the
  # builder overwrites in place each run and clients poll to detect a new build.
  # Short so a new build shows up fast without an edge purge (Toolforge has no
  # Bunny account key); clients also re-fetch it on a hash mismatch. Applies to
  # browsers and to the inner data zone; the site zone doesn't cache the
  # manifest at all (data_manifest rule, issue #43).
  data_manifest_max_age = 60

  # Content-hashed asset URL globs per site kind. Files matching these carry a
  # hash in the path (Hugo `| fingerprint` output, Hugo image processing, Vite's
  # /assets/). Everything else rides the short pull zone default
  # (cache_expiration_time), which is what a deploy needs to bust HTML within
  # minutes without an edge purge.
  #
  # Bunny caps a single edge-rule trigger at 5 patterns, so immutable_assets
  # chunks these into groups of 5 (rule match_type MatchAny ORs the chunks). The
  # image list is only what this site's templates emit (picture.html -> webp +
  # avif); add extensions here if that changes.
  immutable_globs = {
    hugo = [
      "/*.min.*.css", "/*.min.*.js",
      "/*_hu*.webp", "/*_hu*.avif",
      "/fonts/*",
    ]
    spa = ["/assets/*"]
  }

  # Pull zone name per site: canonical hostname with dots as dashes.
  pullzone_names = { for host in keys(local.sites) : host => replace(host, ".", "-") }

  # Flattened (site, hostname) pairs, keyed "<canonical>|<hostname>". Used for
  # pull zone hostnames, DNS records, and the canonical-redirect edge rules.
  site_hostnames = merge([
    for host, cfg in local.sites : {
      for h in concat([host], cfg.aliases) : "${host}|${h}" => {
        site      = host
        hostname  = h
        canonical = host
        domain    = cfg.domain
        cutover   = cfg.cutover
      }
    }
  ]...)

  # Sites that need a /data/* -> storage zone edge rule.
  data_sites = {
    for host, cfg in local.sites : host => cfg if cfg.data_zone != null
  }
}

# One pull zone per site, origin = its storage zone.
resource "bunnynet_pullzone" "site" {
  for_each = local.sites

  name = local.pullzone_names[each.key]

  origin {
    type        = "StorageZone"
    storagezone = bunnynet_storage_zone.this[each.value.origin_zone].id
  }

  routing {
    tier = "Standard"
  }

  # Bunny storage origins emit no Cache-Control, so without an explicit override
  # the edge TTL is undefined. Pin a short default: a deploy is then visible
  # within minutes with no purge (we keep the account API key out of CI on
  # purpose). Content-hashed assets get a longer TTL from immutable_assets below.
  #
  # cache_stale: "offline" serves the cached copy while the origin is
  # unreachable. "updating" also serves it while the edge revalidates in the
  # background - instant, but then the TTL does not bound staleness: the first
  # request after an idle spell gets the old copy however old it is (issue #43).
  #   - hugo: no "updating". brawer/homepage's deploy deletes a replaced hashed
  #     asset once it has been orphaned for BUNNY_ORPHAN_GRACE_HOURS (72 h),
  #     which is only safe if no HTML older than that is still handed out. With
  #     "updating", an edge location nobody visited for a week would serve
  #     week-old HTML pointing at a stylesheet that is already gone (issue #19).
  #   - spa: keeps "updating". brawer/osmviews-app's deploy never deletes old
  #     assets, so old HTML still finds what it references. The one object that
  #     must not be stale there, /data/datapackage.json, is kept out of this
  #     zone's cache by the data_manifest rule below.
  cache_expiration_time         = 300
  cache_expiration_time_browser = 300
  cache_stale                   = each.value.kind == "hugo" ? ["offline"] : ["updating", "offline"]
  strip_cookies                 = true

  # Cache slicing ("Optimize for large object delivery" in the dashboard,
  # EnableCacheSlice in the API). Without it, Bunny only honors byte-range
  # requests against an object it already has fully cached, and even then not
  # reliably (issue #38) - an uncached object is pulled from origin in full
  # before any Range request can be served. Needed here because /data/* client
  # reads (geotiff.js against the osmviews COG, issue #38) request tiny slices
  # of files up to ~600 MiB; only relevant for sites that route /data/* at all.
  cache_chunked = each.value.data_zone != null

  # Monthly egress ceiling - see local.sites. Left unmetered (limit_bandwidth
  # unset) a single hammered zone could run the whole prepaid balance down;
  # this stops the zone instead. `redirected_countries` is deliberately NOT set
  # here: the homepage and the content-hashed bundles are small, so global edge
  # coverage (incl. Asia/LATAM/Africa/Oceania) is worth the higher per-GB rate.
  # Serving only /data/* from the cheap EU+NA regions would need those files on
  # their own hostname - folded into the CORS question in issue #10.
  limit_bandwidth = each.value.bandwidth_cap_gib * 1024 * 1024 * 1024
}

# Custom hostnames. Omitting certificate/certificate_key selects a managed
# Let's Encrypt certificate, which Bunny issues once the hostname resolves to
# the pull zone (i.e. after the registrar nameserver switch). tls_enabled/
# force_ssl track each site's cutover flag: staying false keeps a pre-staged
# domain's managed-cert issuance from being attempted (and failing) while it
# still resolves to its old host.
resource "bunnynet_pullzone_hostname" "site" {
  for_each = local.site_hostnames

  pullzone    = bunnynet_pullzone.site[each.value.site].id
  name        = each.value.hostname
  tls_enabled = each.value.cutover
  force_ssl   = each.value.cutover
}

# 301 every alias hostname to the canonical one, preserving the path.
resource "bunnynet_pullzone_edgerule" "canonical_redirect" {
  for_each = {
    for key, sh in local.site_hostnames : key => sh
    if sh.hostname != sh.canonical
  }

  enabled     = true
  pullzone    = bunnynet_pullzone.site[each.value.site].id
  description = "Redirect ${each.value.hostname} to ${each.value.canonical}"

  actions = [
    {
      type       = "Redirect"
      parameter1 = "https://${each.value.canonical}{{path}}"
      parameter2 = "301"
      parameter3 = null
    }
  ]

  match_type = "MatchAny"
  triggers = [
    {
      type       = "Url"
      match_type = "MatchAny"
      patterns   = ["*://${each.value.hostname}/*"]
      parameter1 = null
      parameter2 = null
    }
  ]

  # Bunny renumbers every rule of a zone when one is added, and ignores an
  # attempt to set the priority back to 0 (the provider's default), so apply
  # would fail forever after (seen in #82). Rule order doesn't matter here.
  lifecycle {
    ignore_changes = [priority]
  }
}

# Content-hashed assets get a longer cache than the pull zone default. Their URL
# changes whenever their bytes change (the build puts a hash in the filename), so
# old and new copies coexist in the storage zone and the deploy pipeline never
# needs to purge (nor be handed the un-scopeable account API key). TTL is
# local.immutable_max_age, see the comment there.
#
# OverrideCacheTime sets the edge TTL; SetResponseHeader sets what the browser
# sees. The match globs are per-site-kind (local.immutable_globs) and have to
# track what each build emits - see brawer/homepage#81 for the Hugo side.
resource "bunnynet_pullzone_edgerule" "immutable_assets" {
  for_each = local.sites

  enabled     = true
  pullzone    = bunnynet_pullzone.site[each.key].id
  description = "Longer cache for content-hashed assets"

  actions = [
    {
      type       = "OverrideCacheTime"
      parameter1 = tostring(local.immutable_max_age)
      parameter2 = null
      parameter3 = null
    },
    {
      type       = "SetResponseHeader"
      parameter1 = "Cache-Control"
      parameter2 = "public, max-age=${local.immutable_max_age}"
      parameter3 = null
    },
  ]

  # Bunny allows at most 5 patterns per trigger, so chunk the globs and OR the
  # chunks (match_type MatchAny).
  match_type = "MatchAny"
  triggers = [
    for chunk in chunklist([for g in local.immutable_globs[each.value.kind] : "*://${each.key}${g}"], 5) : {
      type       = "Url"
      match_type = "MatchAny"
      patterns   = chunk
      parameter1 = null
      parameter2 = null
    }
  ]

  # See canonical_redirect.
  lifecycle {
    ignore_changes = [priority]
  }
}

# History-API fallback for kind == "spa" sites: a client-routed path hit
# directly (e.g. /12/47.3/8.5, not via in-app navigation) 404s against the
# storage zone, so serve index.html instead and let the SPA's own router parse
# the path. /data/* is excluded so a real missing data file stays a 404 rather
# than silently becoming the app shell (issue #39).
#
# Verified live on osmviews.brawer.ch (2026-09-18, temporary probe rule
# pointing at the zone's hello.txt test object, added/removed via the Bunny
# API - not committed): OriginUrl to another pull zone's b-cdn.net host does
# append the original request path when the override URL is bare (the
# data_route rule below relies on exactly that), but when the override URL
# already names a file - as here, .../index.html - Bunny fetches that file
# as-is and does NOT append the request path. So this OriginUrl serves
# index.html's actual content at 200 for any non-excluded 404, confirmed for
# "/", "/12", "/12/47.3", "/12/47.3/8.5", "/some/deep/nonexistent/path", and
# "/assets/does-not-exist.js".
locals {
  spa_sites = { for host, cfg in local.sites : host => cfg if cfg.kind == "spa" }
}

resource "bunnynet_pullzone_edgerule" "spa_fallback" {
  for_each = local.spa_sites

  enabled     = true
  pullzone    = bunnynet_pullzone.site[each.key].id
  description = "History-API fallback: 404 (outside /data/*) -> index.html"

  actions = [
    {
      type       = "OriginUrl"
      parameter1 = "https://${local.pullzone_names[each.key]}.b-cdn.net/index.html"
      parameter2 = null
      parameter3 = null
    }
  ]

  # 404 AND not under /data/*
  match_type = "MatchAll"
  triggers = [
    {
      type       = "StatusCode"
      match_type = "MatchAny"
      patterns   = ["404"]
      parameter1 = null
      parameter2 = null
    },
    {
      type       = "Url"
      match_type = "MatchNone"
      patterns   = ["*://${each.key}/data/*"]
      parameter1 = null
      parameter2 = null
    },
  ]

  # See canonical_redirect.
  lifecycle {
    ignore_changes = [priority]
  }
}

# A bare pull zone (b-cdn.net only, no custom hostname) fronting the project's
# data storage zone. It exists purely as the target of the /data/* edge rule
# below: Bunny's edge-rule "Origin Storage Zone" action (OriginStorage) is
# rejected with "Storage zone not valid" regardless of parameter form, so the
# supported path is an OriginUrl override to another pull zone's b-cdn.net host.
resource "bunnynet_pullzone" "data" {
  for_each = local.data_sites

  name = "${local.pullzone_names[each.key]}-data"

  origin {
    type        = "StorageZone"
    storagezone = bunnynet_storage_zone.this[each.value.data_zone].id
  }

  routing {
    tier = "Standard"
  }

  # This inner zone is a second cache tier in front of the storage zone (the
  # site zone reaches it via the data_route OriginUrl rewrite). Pin it short so
  # an overwritten datapackage.json can't sit stale here after the site zone has
  # already expired its own copy. Dated files also get this TTL here, which is
  # harmless: the site-zone data_immutable rule caches them long, so this tier is
  # asked for them rarely and revalidates cheaply against the storage ETag.
  #
  # No "updating" in cache_stale: with it, the first request after the TTL ran
  # out got the previous manifest however long ago it was cached, so a rarely
  # polled datapackage.json kept announcing the old build (issue #43). An
  # expired copy is now revalidated before it is served; "offline" still covers
  # an unreachable storage origin.
  cache_expiration_time         = local.data_manifest_max_age
  cache_expiration_time_browser = local.data_manifest_max_age
  cache_stale                   = ["offline"]

  # See the site zone's cache_chunked above (issue #38) - this inner zone is
  # the one that actually talks to the storage origin, so it also needs cache
  # slicing for Range requests to reach the client as 206 Partial Content.
  cache_chunked = true

  # Monthly egress ceiling - see local.sites[*].data_bandwidth_cap_gib. Clients
  # reach this zone only through the site zone's /data/* OriginUrl hop, so in
  # practice its counter tracks the site zone's data misses.
  limit_bandwidth = each.value.data_bandwidth_cap_gib * 1024 * 1024 * 1024
}

# Route /data/* on the site to its data pull zone. Bunny appends the request
# path to the OriginUrl, so /data/x is fetched as <data-pz>.b-cdn.net/data/x
# and served from key data/x in the data storage zone.
resource "bunnynet_pullzone_edgerule" "data_route" {
  for_each = local.data_sites

  enabled     = true
  pullzone    = bunnynet_pullzone.site[each.key].id
  description = "Route /data/* to ${bunnynet_pullzone.data[each.key].name}"

  actions = [
    {
      type       = "OriginUrl"
      parameter1 = "https://${bunnynet_pullzone.data[each.key].name}.b-cdn.net"
      parameter2 = null
      parameter3 = null
    }
  ]

  match_type = "MatchAny"
  triggers = [
    {
      type       = "Url"
      match_type = "MatchAny"
      patterns   = ["*://${each.key}/data/*"]
      parameter1 = null
      parameter2 = null
    }
  ]

  # See canonical_redirect.
  lifecycle {
    ignore_changes = [priority]
  }
}

# Cache policy for /data/*, applied on the site zone so it reaches the client
# through the data_route OriginUrl rewrite (verified: the site zone's cache
# settings pass through that hop). The model is "datapackage.json is the only
# mutable object under /data/, everything else is immutable by its dated URL",
# so the split is expressed as a negative match rather than a file-type list -
# osmdiffs' *.pmtiles / *.parquet then need no config change.
resource "bunnynet_pullzone_edgerule" "data_immutable" {
  for_each = local.data_sites

  enabled     = true
  pullzone    = bunnynet_pullzone.site[each.key].id
  description = "Longer cache for dated /data/ files (all but datapackage.json)"

  actions = [
    {
      type       = "OverrideCacheTime"
      parameter1 = tostring(local.data_immutable_max_age)
      parameter2 = null
      parameter3 = null
    },
    {
      type       = "SetResponseHeader"
      parameter1 = "Cache-Control"
      parameter2 = "public, max-age=${local.data_immutable_max_age}"
      parameter3 = null
    },
  ]

  # under /data/ AND not the manifest
  match_type = "MatchAll"
  triggers = [
    {
      type       = "Url"
      match_type = "MatchAny"
      patterns   = ["*://${each.key}/data/*"]
      parameter1 = null
      parameter2 = null
    },
    {
      type       = "Url"
      match_type = "MatchNone"
      patterns   = ["*://${each.key}/data/datapackage.json"]
      parameter1 = null
      parameter2 = null
    },
  ]

  # See canonical_redirect.
  lifecycle {
    ignore_changes = [priority]
  }
}

# The manifest is not cached on the site zone at all (OverrideCacheTime 0):
# that zone's cache_stale "updating" would otherwise hand out an arbitrarily old
# copy to the first request after an idle spell, and Bunny has no per-path
# switch for it (issue #43). Every manifest request is passed to the inner data
# zone, which caches it for data_manifest_max_age without stale-while-updating.
# The file is ~2 KB, so the extra hop costs nothing. Browsers still get
# max-age=data_manifest_max_age.
resource "bunnynet_pullzone_edgerule" "data_manifest" {
  for_each = local.data_sites

  enabled     = true
  pullzone    = bunnynet_pullzone.site[each.key].id
  description = "No edge cache for the overwritten-in-place /data/datapackage.json"

  actions = [
    {
      type       = "OverrideCacheTime"
      parameter1 = "0"
      parameter2 = null
      parameter3 = null
    },
    {
      type       = "SetResponseHeader"
      parameter1 = "Cache-Control"
      parameter2 = "public, max-age=${local.data_manifest_max_age}"
      parameter3 = null
    },
  ]

  match_type = "MatchAny"
  triggers = [
    {
      type       = "Url"
      match_type = "MatchAny"
      patterns   = ["*://${each.key}/data/datapackage.json"]
      parameter1 = null
      parameter2 = null
    }
  ]

  # See canonical_redirect.
  lifecycle {
    ignore_changes = [priority]
  }
}
