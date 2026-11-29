# Adopt resources if this caller uses the state of the earlier standalone root.
moved {
  from = terraform_data.topology
  to   = module.cutover.terraform_data.topology
}

moved {
  from = terraform_data.backlog
  to   = module.cutover.terraform_data.backlog
}
