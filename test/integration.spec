%% MongoDB-dependent Common Test integration suites.
{suites, ".", [
  auth_SUITE,
  batchsize_behavior_SUITE,
  bson_format_SUITE,
  buildinfo_auth_SUITE,
  error_handling_SUITE,
  mc_worker_api_SUITE,
  mongo_api_SUITE,
  op_msg_auth_source_SUITE,
  property_SUITE,
  protocol_detection_SUITE,
  srv_connect_SUITE,
  switch_db_SUITE,
  tcp_keepalive_SUITE
]}.
