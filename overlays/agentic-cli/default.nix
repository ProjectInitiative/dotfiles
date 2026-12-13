{ channels, inputs, ... }:
final: prev: {
  inherit (channels.ai-tools) antigravity-cli;
}
