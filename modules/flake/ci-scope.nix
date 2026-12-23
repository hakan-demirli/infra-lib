{ lib }:
lib.mkOption {
  type = lib.types.enum [
    "native"
    "portable"
  ];
  default = "native";
  description = "Systems on which the CI builds the checks: each system (native) or one system (portable).";
}
