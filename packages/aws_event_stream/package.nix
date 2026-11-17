{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/aws_event_stream" = mkGleamPackage {dir = ./.;};
  };
}
