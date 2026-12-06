rec {
  name = "cryptroot";

  wrap =
    encryption: content:
    if encryption == null then
      content
    else
      {
        type = "luks";
        inherit name content;
        settings.allowDiscards = true;
      };
}
