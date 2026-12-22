{
  options,
  config,
  lib,
  pkgs,
  namespace,
  osConfig ? { },
  ...
}:
with lib;
with lib.${namespace};
let
  cfg = config.${namespace}.browsers.firefox;
  # null-guard for standalone-HM (container) contexts
  isGraphical = if osConfig != null then osConfig.${namespace}.isGraphical else false;
in
{
  options.${namespace}.browsers.firefox = with types; {
    enable = mkBoolOpt false "Whether or not to enable firefox browser";
  };

  config = mkIf (cfg.enable && isGraphical) {

    home = {
      packages = [
        (pkgs.firefox.override {
          extraPolicies = {
            Preferences = {
              "media.webrtc.camera.allow-pipewire" = {
                Value = true;
                Status = "default";
              };
              "media.hardware-video-decoding.force-enabled" = {
                Value = true;
                Status = "default";
              };
              "media.hardware-video-decoding-vulkan.enabled" = {
                Value = true;
                Status = "default";
              };
              "media.hardware-video-decoding-vulkan.direct-export.enabled" = {
                Value = true;
                Status = "default";
              };
              "media.hardware-video-decoding-vulkan.force-enabled" = {
                Value = true;
                Status = "default";
              };
              "widget.dmabuf.force-enabled" = {
                Value = true;
                Status = "default";
              };
            };
          };
        })
      ];

      # programs.firefox = {
      #   enable = true;
      #   profiles = {
      #     id = 0;
      #     name = "default";
      #     isdefault = true;
      #     settings = {

      #     };

      #     search = {
      #       force = true;
      #       default = "duckduckgo";
      #       order = [ "duckduckgo" "google" ];
      #     };

      #     extensions = with pkgs.nur.repos.rycee.firefox-addons; [
      #       bitwarden
      #       darkreader
      #       bypass-paywalls-clean
      #       greasemonkey
      #       tampermonkey
      #       sponsorblock
      #       tree-style-tab
      #       ublock-origin
      #       return-youtube-dislike
      #       youtube-popout-player
      #     ];

      #   };
      # };

    };
  };
}
