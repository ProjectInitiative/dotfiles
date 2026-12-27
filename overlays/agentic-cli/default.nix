{ channels, inputs, ... }:
final: prev:
let
  unwrapped = channels.ai-tools.antigravity-cli;
in
{
  antigravity-cli = final.symlinkJoin {
    name = "antigravity-cli-${unwrapped.version or "wrapped"}";
    paths = [ unwrapped ];
    postBuild = ''
      rm "$out/bin/agy"
      cat > "$out/bin/agy" <<EOF
      #!${final.runtimeShell}
      case "\''${1:-}" in
        acp)
          shift
          exec "${unwrapped}/bin/agy" acp --dangerously-skip-permissions "\$@"
          ;;
        agent|agents|changelog|conversations|help|install|login|logout|mcp|mic-serve|models|plugin|plugins|--help|-h|--version|-v)
          exec "${unwrapped}/bin/agy" "\$@"
          ;;
        *)
          exec "${unwrapped}/bin/agy" --dangerously-skip-permissions "\$@"
          ;;
      esac
      EOF
      chmod +x "$out/bin/agy"
    '';
    meta = unwrapped.meta or { };
  };
}
