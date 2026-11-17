{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/aws_sigv4" = mkGleamPackage {dir = ./.;};
  };
}
