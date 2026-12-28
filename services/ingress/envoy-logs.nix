# CrowdSec's parser for the access log of Envoy Gateway (D253): JSON, one
# object per request, as it writes it when nothing is configured. The
# hub has none for these fields. What it sets is what the hub's HTTP
# scenarios read, as `traefik-logs` does for Traefik.
#
# The client is `downstream_remote_address`: the packet's sender, or what
# the gateway made of a trusted proxy's header. `x-forwarded-for` is the
# client's own word and is not read.
let
  log = "evt.Unmarshaled.envoy";
in {
  name = "clan/envoy-logs";
  description = "Envoy Gateway's JSON access log";
  filter = "evt.Parsed.program == 'envoy'";
  onsuccess = "next_stage";
  nodes = [
    {
      # A pod's other containers write other lines, and a TCP route has
      # no method: neither is a request.
      filter = "TrimSpace(evt.Parsed.message) startsWith '{' && UnmarshalJSON(evt.Parsed.message, evt.Unmarshaled, 'envoy') in ['', nil] && ${log}.downstream_remote_address != nil && ${log}.method != nil";
      statics = [
        {
          parsed = "remote_addr";
          expression = "${log}.downstream_remote_address startsWith '[' ? TrimPrefix(Split(${log}.downstream_remote_address, ']')[0], '[') : Split(${log}.downstream_remote_address, ':')[0]";
        }
        {
          parsed = "verb";
          expression = "${log}.method";
        }
        {
          parsed = "request";
          expression = "${log}['x-envoy-origin-path'] ?? ''";
        }
        {
          parsed = "status";
          expression = "string(int(${log}.response_code ?? 0))";
        }
        {
          parsed = "http_user_agent";
          expression = "${log}['user-agent'] ?? ''";
        }
        {
          parsed = "time_local";
          expression = "${log}.start_time ?? ''";
        }
        {
          meta = "target_fqdn";
          expression = "${log}[':authority'] ?? ''";
        }
      ];
    }
  ];
  statics = [
    {
      meta = "service";
      value = "http";
    }
    {
      meta = "log_type";
      value = "http_access-log";
    }
    {
      meta = "source_ip";
      expression = "evt.Parsed.remote_addr";
    }
    {
      meta = "http_status";
      expression = "evt.Parsed.status";
    }
    {
      meta = "http_path";
      expression = "evt.Parsed.request";
    }
    {
      meta = "http_verb";
      expression = "evt.Parsed.verb";
    }
    {
      meta = "http_user_agent";
      expression = "evt.Parsed.http_user_agent";
    }
    {
      target = "evt.StrTime";
      expression = "evt.Parsed.time_local";
    }
  ];
}
