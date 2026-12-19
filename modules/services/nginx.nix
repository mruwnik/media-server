{ config, lib, pkgs, ... }:

let
  primaryEmail = config.ahiru.primaryUser.email;
  # Server-level, so they only hold while no location has an add_header of its
  # own. SAMEORIGIN, not DENY: calibre-web sends SAMEORIGIN itself and two
  # different values conflict. same-origin, not no-referrer: Flask-WTF
  # (calibre-web) rejects HTTPS form posts that carry no Referer.
  securityHeaders = hsts: ''
    add_header Strict-Transport-Security "${hsts}" always;
    add_header X-Frame-Options SAMEORIGIN always;
    add_header X-Content-Type-Options nosniff always;
    add_header Referrer-Policy same-origin always;
  '';
in
{
  # Group for services that need to read htpasswd file
  users.groups.htpasswd-readers = {};

  # Add nginx to the htpasswd-readers group
  users.users.nginx.extraGroups = [ "htpasswd-readers" ];

  # ACME (Let's Encrypt) configuration
  security.acme = {
    acceptTerms = true;
    defaults.email = primaryEmail;
    defaults.keyType = "ec384";
  };

  # Ports 80/443 defined in networking.nix

  # Shared htpasswd file - created by tmpfiles, populated by deploy-secrets.sh
  systemd.tmpfiles.rules = [
    "f /etc/shared-htpasswd 0640 root htpasswd-readers -"
  ];

  services.nginx = {
    enable = true;

    # Recommended settings
    recommendedGzipSettings = true;
    recommendedOptimisation = true;
    recommendedProxySettings = true;
    recommendedTlsSettings = true;

    # A second error log, next to stderr (the journal, which log-review reads):
    # CrowdSec tails this file for failed basic-auth logins and limit_req hits.
    appendConfig = "error_log /var/log/nginx/error.log;";

    # Password guessing on the MCP login form: only POSTs count (an empty key
    # is not limited), so loading the page never trips it.
    appendHttpConfig = ''
      map $request_method $login_limit_key {
        POST    $binary_remote_addr;
        default "";
      }
      limit_req_zone $login_limit_key zone=login:1m rate=5r/m;
      limit_req_status 429;

      # Basic-auth guessing on media.ahiru.pl. nginx can't limit only failed
      # logins, so this caps all requests per outside IP; the burst covers
      # album-art and cover-thumbnail grids. LAN gets an empty key (unlimited).
      geo $auth_limit_lan {
        default        0;
        192.168.0.0/24 1;
      }
      map $auth_limit_lan $auth_limit_key {
        1       "";
        default $binary_remote_addr;
      }
      limit_req_zone $auth_limit_key zone=auth:1m rate=5r/s;
      # Unauthenticated OAuth dynamic client registration on ahiru.pl.
      limit_req_zone $auth_limit_key zone=register:1m rate=5r/m;
      # OAuth authorize/token: a real login flow is a handful of requests.
      limit_req_zone $auth_limit_key zone=oauth:1m rate=10r/m;
    '';

    # Catch-all default server: reject requests that don't match a known vhost
    # (e.g. direct hits to the server's IP). Prevents nginx from borrowing
    # ahiru.pl's cert and serving its content to unknown-Host requests.
    virtualHosts."_default_" = {
      default = true;
      rejectSSL = true;
      locations."/".return = "444";
    };

    # www.ahiru.pl -> the blog. HTTP goes to https://www first, so the browser
    # sees the HSTS header for this name before leaving it.
    virtualHosts."www.ahiru.pl" = {
      enableACME = true;
      forceSSL = true;
      globalRedirect = "ahiru.pl";
      extraConfig = securityHeaders "max-age=31536000; includeSubDomains";
    };

    # ahiru.pl - Hugo static blog
    virtualHosts."ahiru.pl" = {
      enableACME = true;
      forceSSL = true;
      # A symlink committed to the blog repo would otherwise serve any file
      # nginx can read; only the `current` swap link in the root is allowed.
      root = "/var/www/ahiru-site/current";

      locations."/" = {
        tryFiles = "$uri $uri/ =404";
        index = "index.html";
      };

      # Custom 404 page
      extraConfig = ''
        error_page 404 /404.html;
        disable_symlinks on from=$document_root;
        # includeSubDomains: every ahiru.pl name served anywhere is HTTPS.
        ${securityHeaders "max-age=31536000; includeSubDomains"}
      '';

      # Local MCP server - /mcp (manages its own auth)
      locations."^~ /mcp" = {
        proxyPass = "http://127.0.0.1:3001";
        proxyWebsockets = true;
        extraConfig = ''
          proxy_intercept_errors off;
        '';
      };

      # OAuth endpoints for MCP server (at root level due to fastmcp behavior)
      locations."/authorize" = {
        proxyPass = "http://127.0.0.1:3001/authorize";
        extraConfig = ''
          proxy_intercept_errors off;
          limit_req zone=oauth burst=10 nodelay;
        '';
      };
      locations."/token" = {
        proxyPass = "http://127.0.0.1:3001/token";
        extraConfig = ''
          proxy_intercept_errors off;
          limit_req zone=oauth burst=10 nodelay;
        '';
      };
      locations."/revoke" = {
        proxyPass = "http://127.0.0.1:3001/revoke";
        extraConfig = ''
          proxy_intercept_errors off;
          limit_req zone=oauth burst=10 nodelay;
        '';
      };
      locations."/register" = {
        proxyPass = "http://127.0.0.1:3001/register";
        extraConfig = ''
          proxy_intercept_errors off;
          limit_req zone=register burst=3 nodelay;
        '';
      };
      locations."/login" = {
        proxyPass = "http://127.0.0.1:3001/login";
        extraConfig = ''
          proxy_intercept_errors off;
          limit_req zone=login burst=5 nodelay;
        '';
      };
      # Language Lens extension sync (bearer auth, like /mcp)
      locations."= /learn/sync" = {
        proxyPass = "http://127.0.0.1:3001/learn/sync";
        extraConfig = ''
          proxy_intercept_errors off;
        '';
      };
      locations."/.well-known/" = {
        proxyPass = "http://127.0.0.1:3001/.well-known/";
        extraConfig = ''
          proxy_intercept_errors off;
        '';
      };
    };

    # media.ahiru.pl - services portal
    virtualHosts."media.ahiru.pl" = {
      enableACME = true;
      forceSSL = true;
      root = "/var/www/media";
      extraConfig = ''
        limit_req zone=auth burst=200 nodelay;
        ${securityHeaders "max-age=31536000"}
      '';

      # Static files
      locations."/" = {
        tryFiles = "$uri $uri/ =404";
        index = "index.html";
      };

      # Direct video file access for the anime watch flow (spec 2026-07-08).
      # LAN needs no auth; outside takes the shared htpasswd (browsers) or an
      # MCP OAuth bearer token (mpv client), so the laptop needs no password.
      # Only video/subtitle files are fetchable; listing is open for browsing.
      # nginx serves byte ranges on static files natively.
      locations."/files/" = {
        alias = "/media/data/";
        basicAuthFile = "/etc/shared-htpasswd";
        extraConfig = ''
          satisfy any;
          allow 192.168.0.0/24;
          deny all;
          auth_request /_files_auth;

          autoindex on;
          charset utf-8;
          # A symlink named *.mkv could otherwise serve any file nginx can read.
          disable_symlinks on;

          # Only these subtrees exist under /files/. Using if+return (rather
          # than nested locations) avoids the nested-location/alias quirk
          # where a dot anywhere in a directory name (e.g.
          # Anime/Frieren.S01.1080p/) fooled the old extension-filter regex
          # into 403ing directory listings.
          if ($uri ~ "^/files/(?!$|Anime/|Films/|Serials/|Unsorted/)") {
            return 404;
          }
          # autoindex only hides dot entries from the parent's listing;
          # Unsorted/.session/ and .watch/ listed every torrent ever added.
          if ($uri ~ "/\.") {
            return 404;
          }

          # Fetchable: directory listings (trailing /) or allowed media/
          # subtitle extensions, matched case-insensitively so Show.MKV
          # works. The old regex required a literal dot to engage, so
          # extensionless files (e.g. /files/Unsorted/SOMEFILE) fell through
          # and were served instead of rejected; anchoring on "ends with / or
          # .ext" closes that gap.
          if ($uri !~* "(/|\.(mkv|mp4|avi|webm|m4v|ogm|vob|ass|srt|ssa|sub|idx|vtt))$") {
            return 403;
          }
        '';
      };

      locations."= /_files_auth" = {
        proxyPass = "http://127.0.0.1:3001/files-auth";
        extraConfig = ''
          internal;
          proxy_pass_request_body off;
          proxy_set_header Content-Length "";
        '';
      };

      # Calibre-web - /books
      # Use calibre-web's built-in reverse-proxy support (ReverseProxied reads
      # X-Script-Name) so Flask's url_for() prefixes EVERY generated URL with
      # /books. This replaces the old sub_filter hack, which rewrote src="/ but
      # not srcset="/, leaving cover thumbnails (/cover/<id>/sm) un-prefixed and
      # 404ing — so the grid showed blank covers.
      locations."/books" = {
        return = "301 /books/";
      };
      locations."/books/" = {
        proxyPass = "http://127.0.0.1:8083/";
        proxyWebsockets = true;
        basicAuthFile = "/etc/shared-htpasswd";
        # NB: do NOT set Host / X-Forwarded-Host / X-Forwarded-For here —
        # recommendedProxySettings already includes them. Duplicating Host sends
        # two Host headers, which calibre-web's Tornado rejects ("Multiple host
        # headers not allowed") → 502. Only the calibre-specific headers belong
        # here; X-Scheme (not X-Forwarded-Proto) is what ReverseProxied reads.
        extraConfig = ''
          proxy_set_header X-Remote-User $remote_user;
          proxy_set_header X-Script-Name /books;
          proxy_set_header X-Scheme $scheme;
          # Allow large ebook uploads (default is 1M -> 413). Scanned PDFs can
          # be hundreds of MB. Also give calibre-web time to ingest/convert.
          client_max_body_size 1024m;
          proxy_read_timeout 600s;
        '';
      };

      # Radicale CalDAV - /radicale/
      locations."/radicale/" = {
        proxyPass = "http://127.0.0.1:5232/";
        extraConfig = ''
          proxy_set_header X-Script-Name /radicale;
          proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
          proxy_set_header Host $host;
        '';
      };

      # Radicale's management UI: DAV clients never use it, and it is the
      # one proxied app page with no nginx auth in front.
      locations."/radicale/.web".return = "404";

      # Flood torrent UI - /torrents
      locations."/torrents" = {
        return = "301 /torrents/";
      };
      locations."/torrents/" = {
        proxyPass = "http://127.0.0.1:3000";
        proxyWebsockets = true;
        basicAuthFile = "/etc/shared-htpasswd";
      };

      # myMPD music UI - /music
      locations."/music" = {
        return = "301 /music/";
      };
      locations."/music/" = {
        proxyPass = "http://127.0.0.1:8080/";
        proxyWebsockets = true;
        basicAuthFile = "/etc/shared-htpasswd";
      };
    };
  };
}
