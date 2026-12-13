server           = true
bootstrap_expect = 1
node_name        = "registry"
datacenter       = "bololo"
data_dir         = "/consul/data"
bind_addr        = "127.0.0.1"
client_addr      = "0.0.0.0"
log_level        = "INFO"

disable_update_check = true
disable_coordinates  = true

ports {
  http     = 8500
  dns      = 8600
  https    = -1
  grpc     = -1
  grpc_tls = -1
  serf_wan = -1
}

performance {
  raft_multiplier = 1
}

dns_config {
  only_passing = true
  node_ttl     = "0s"
  service_ttl {
    "*" = "0s"
  }
}

acl {
  enabled        = true
  default_policy = "deny"
  down_policy    = "deny"
}
