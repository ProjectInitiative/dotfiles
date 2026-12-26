{
  options,
  config,
  lib,
  pkgs,
  namespace,
  inputs,
  ...
}:
with lib;
with lib.${namespace};
let
  cfg = config.${namespace}.suites.ai;

  jsonFormat = pkgs.formats.json { };

  # REA's Ghidra provider requires a Ghidra 12.1.x install (verified build
  # 12.1.4); nixpkgs still pins 12.0.4, which REA rejects with
  # `unsupported_version` (GHIDRA_INSTALL_DIR is otherwise correct).
  # Use ghidra-bin (the prebuilt release) — `pkgs.ghidra` is the from-source
  # build whose nix patches do not apply to 12.1.4.
  reaGhidraSrc = pkgs.ghidra-bin.overrideAttrs (old: {
    version = "12.1.4";
    versiondate = "20260921";
    src = pkgs.fetchzip {
      url = "https://github.com/NationalSecurityAgency/ghidra/releases/download/Ghidra_12.1.4_build/ghidra_12.1.4_PUBLIC_20260921.zip";
      hash = "sha256-ZD4Vs1i7BMvrneAbAiOc7F9iBj64Rbom+PaVO//TzK8=";
    };
  }
  # Building the x86_64 host config on the aarch64 box (FEX emulation): the
  # auto-patchelf hook's python env resolves sys.prefix to the base python
  # because FEX resets argv[0] on the guest's execve, so elftools is missing.
  # Point the interpreter at pyelftools explicitly. Only when the env var is
  # set (needs --impure); a native x86_64 build does not need it.
  // optionalAttrs (builtins.getEnv "BUILD_X86_ON_ARM" == "true") {
    NIX_PYTHONPATH = "${pkgs.python3Packages.pyelftools}/lib/python3.13/site-packages";
  });

  # ghidra-bin 12.1.4 ships only linux_x86_64/win_x86_64 native decompiler
  # binaries. On aarch64 REA needs os/linux_arm_64/{decompile,sleigh}, so build
  # them from the release's own bundled C++ sources.
  reaGhidraDecompiler = pkgs.stdenv.mkDerivation {
    pname = "ghidra-decompiler";
    version = "12.1.4";
    src = "${reaGhidraSrc}/lib/ghidra/Ghidra/Features/Decompiler/src/decompile/cpp";
    nativeBuildInputs = with pkgs; [
      gnumake
      bison
      flex
    ];
    buildInputs = [ pkgs.zlib ];
    buildPhase = ''
      runHook preBuild
      mkdir -p ghi_opt sla_opt
      make -j$NIX_BUILD_CORES ghidra_opt sleigh_opt \
        ARCH_TYPE= OSDIR=linux_arm_64 \
        ADDITIONAL_FLAGS="-I${pkgs.zlib.dev}/include" \
        LNK="-lz -L${pkgs.zlib}/lib"
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      install -Dm755 ghidra_opt $out/bin/decompile
      install -Dm755 sleigh_opt $out/bin/sleigh
      runHook postInstall
    '';
  };

  reaGhidra = pkgs.runCommand "ghidra-12.1.4-arm64" { } ''
    mkdir -p $out/lib
    cp -a ${reaGhidraSrc}/lib/ghidra $out/lib/ghidra
    chmod -R u+w $out/lib/ghidra
    d=$out/lib/ghidra/Ghidra/Features/Decompiler/os/linux_arm_64
    mkdir -p $d
    cp ${reaGhidraDecompiler}/bin/decompile $d/decompile
    cp ${reaGhidraDecompiler}/bin/sleigh $d/sleigh
    chmod +x $d/decompile $d/sleigh
  '';

  # TensorFold GLM accepts per-request reasoning_effort. Its native levels are
  # low, high, and max; minimal aliases low and medium aliases high.
  glmReasoningOverride = {
    reasoning = true;
    thinkingLevelMap = {
      off = "none";
      minimal = "low";
      low = "low";
      medium = "medium";
      high = "high";
      max = "max";
    };
    input = [
      "text"
      "image"
    ];
    maxTokens = 32768;
    compat = {
      supportsDeveloperRole = false;
      supportsReasoningEffort = true;
      maxTokensField = "max_tokens";
    };
  };

  # omp modelOverrides for the dgx-spark LiteLLM routes (all three providers).
  #
  # `api: openai-completions` is forced per model because omp's litellm
  # discovery picks `openai-responses` for any model whose LiteLLM backend is
  # `openai/...` (dgx-spark's is `openai/dgx-spark`). ai-proxy only routes
  # dgx-spark on /v1/chat/completions; /v1/responses answers 404
  # "Received Model Group=dgx-spark".
  #
  # `dgx-spark/DeepSeek-V4.1-Flash-1214` is the live id LiteLLM lists for the
  # wildcard deployment. /model/info carries no limits for it, so omp fell back
  # to 128K context and auto-compaction failed on long sessions ("cannot create
  # headroom"). Pin it to the same 1M/32K as the dgx-spark alias.
  # omp ignores pi's `thinkingLevelMap` (the key does not exist in omp), so
  # these overrides must use omp's `thinking: {mode, efforts}` schema. The
  # 1214 encoding's native tiers are low=50, high=75, max=100 (the same ladder
  # as the engine's bench/piturn/models.json). dsfront also accepts
  # minimal/medium/xhigh/ultra, but medium and xhigh collapse to 75 (=high);
  # omp's generic fallback ladder (minimal..xhigh, no max) advertised those
  # aliases and clamped max down to xhigh. Expose only the native tiers.
  # `reasoningDisableMode: none-effort` makes `off` send reasoning_effort
  # "none" (dsfront chat mode); the default lowest-effort mode would send
  # "low" (budget 50) instead of disabling thinking.
  ompDgxSparkCompat = {
    maxTokensField = "max_tokens";
    reasoningDisableMode = "none-effort";
    supportsDeveloperRole = false;
    supportsReasoningEffort = true;
  };
  ompDgxSparkThinking = {
    mode = "effort";
    efforts = [
      "low"
      "high"
      "max"
    ];
    defaultLevel = "high";
  };
  ompDgxSparkOverrides = {
    dgx-spark = {
      api = "openai-completions";
      compat = ompDgxSparkCompat;
      input = [
        "text"
        "image"
      ];
      maxTokens = 32768;
      reasoning = true;
      thinking = ompDgxSparkThinking;
    };
    dgx-spark-gated = {
      api = "openai-completions";
      compat = ompDgxSparkCompat;
      input = [ "text" ];
      maxTokens = 32768;
    };
    "dgx-spark/DeepSeek-V4.1-Flash-1214" = {
      api = "openai-completions";
      compat = ompDgxSparkCompat;
      contextWindow = 1048576;
      input = [
        "text"
        "image"
      ];
      maxTokens = 32768;
      reasoning = true;
      thinking = ompDgxSparkThinking;
    };
  };

  # Build github-mcp-server wrapper that reads GITHUB_TOKEN from sops at runtime
  githubMcpWrapper = pkgs.writeShellScriptBin "github-mcp-server" ''
    export GITHUB_TOKEN="$(cat /run/secrets/github_pat)"
    exec ${pkgs.github-mcp-server}/bin/github-mcp-server "$@"
  '';

  # Collect enabled MCP servers
  enabledServers = lib.filterAttrs (name: server: server.enable) cfg.mcp.servers;

  # Pi MCP config — same servers, different format. Keep each server available
  # through pi-mcp-adapter's single `mcp` proxy tool instead of injecting every
  # server's tool schemas directly into model context.
  # remote → streamable-http SSE (supported by pi-mcp-adapter)
  mcpPiJson = builtins.mapAttrs (
    name: server:
    if server.type == "remote" then
      {
        type = "streamable-http";
        url = server.url;
        directTools = false;
      }
    else
      {
        command = server.command;
        args = server.args;
        directTools = false;
      }
      // lib.optionalAttrs (server.env != { }) { env = server.env; }
  ) enabledServers;

  mcpPiConfig = {
    mcpServers = mcpPiJson;
  };

  generatedMcpConfig = jsonFormat.generate "mcp.json" mcpPiConfig;

  # Antigravity (agy) MCP config (~/.gemini/config/mcp_config.json).
  # agy supports stdio and Streamable HTTP (`url`), not legacy HTTP+SSE (/sse).
  # Bridge `"remote"` (/sse) servers via mcp-remote over stdio.
  mcpAgyJson = builtins.mapAttrs (
    name: server:
    if server.type == "streamable-http" then
      { url = server.url; }
    else if server.type == "remote" then
      {
        command = "${pkgs.nodejs}/bin/npx";
        args = [
          "-y"
          "mcp-remote"
          server.url
          "--transport"
          "sse-only"
        ]
        ++ lib.optional (lib.hasPrefix "http://" server.url) "--allow-http";
      }
    else
      {
        command = server.command;
        args = server.args;
      }
      // lib.optionalAttrs (server.env != { }) { env = server.env; }
  ) enabledServers;

  mcpAgyConfig = {
    mcpServers = mcpAgyJson;
  };

  generatedAgyMcpConfig = jsonFormat.generate "mcp_config.json" mcpAgyConfig;
in
{
  options.${namespace}.suites.ai = with types; {
    enable = mkBoolOpt false "Whether or not to enable AI agent tooling.";

    agent = {
      antigravity = {
        enable = mkBoolOpt true "Install the antigravity-cli agent.";
      };
      claude = {
        enable = mkBoolOpt true "Install claude-code agent.";
      };
      pi-coding = {
        enable = mkBoolOpt true "Install pi-coding-agent.";
      };
      # omp (Oh My Pi) — parallel trial with pi (keel OQ-0040). Purely
      # additive: writes only ~/.omp/ while pi keeps ~/.pi/. Flip false to end.
      omp = {
        enable = mkBoolOpt true "Install omp (Oh My Pi) in parallel with pi.";
      };
    };

    mcp = {
      enable = mkBoolOpt true "Configure MCP servers for AI agents.";

      servers = mkOption {
        type = types.attrsOf (
          types.submodule {
            options = {
              enable = mkEnableOption "this MCP server";
              type = mkOption {
                type = types.enum [
                  "stdio"
                  "remote"
                  "streamable-http"
                ];
                description = "MCP transport type";
              };
              url = mkOption {
                type = types.nullOr types.str;
                default = null;
                description = "URL for remote/streamable-http servers";
              };
              command = mkOption {
                type = types.nullOr types.str;
                default = null;
                description = "Command for stdio servers";
              };
              args = mkOption {
                type = types.listOf types.str;
                default = [ ];
                description = "Arguments for stdio servers";
              };
              env = mkOption {
                type = types.attrsOf types.str;
                default = { };
                description = "Environment variables for stdio servers";
              };
            };
          }
        );
        default = {
          k8s-cc = {
            enable = true;
            type = "remote";
            url = "http://mcp-system-mcp-lb-cc.taildeab2.ts.net/sse";
          };
          k8s-mc = {
            enable = true;
            type = "remote";
            url = "http://mcp-system-mcp-lb-mc.taildeab2.ts.net/sse";
          };
          # Grafana MCP on dinghy — Loki LogQL log query for any host, plus
          # dashboards/alerts read access (token RBAC-scoped on the Grafana
          # side).
          grafana = {
            enable = true;
            type = "remote";
            url = "http://dinghy.taildeab2.ts.net:8000/sse";
          };
          # REA: Reverse Engineer Anything — stdio MCP server from the
          # nix-packaged rea-agents; spawns lazily on first tool call.
          # The Android (jadx) provider needs REA's pinned jadx-headless-mcp
          # JAR (REA never downloads it) plus a full JDK with jdk.compiler
          # (REA compiles a source bridge against the JAR at admission).
          rea = {
            enable = true;
            type = "stdio";
            command = lib.getExe pkgs.${namespace}.rea-agents;
            args = [ "mcp" ];
            env = {
              REA_JADX_MCP_JAR = "${
                pkgs.${namespace}.jadx-headless-mcp
              }/share/java/jadx-headless-mcp-0.7.1-all.jar";
              JAVA_HOME = "${pkgs.jdk}";
              # Ghidra provider: REA's native-binary decompiler backend. Without
              # this every analysis tool returns provider_unavailable (only
              # open_binary works). Nixpkgs' ghidra wrapper puts the install
              # tree under lib/ghidra (the dir containing support/, Ghidra/).
              GHIDRA_INSTALL_DIR = "${reaGhidra}/lib/ghidra";
            };
          };
        };
        description = "MCP server configurations. Each attr name is the MCP server identifier.";
      };
    };
  };

  # mkMerge split: the MCP config generation must work STANDALONE (without
  # the full AI suite) so headless contexts (argo-lite container) can give
  # pi access to the remote MCP servers without installing agents/packages.
  config = mkMerge [
    (mkIf cfg.mcp.enable {
      # Generated Pi MCP config from the enabled server definitions.
      home.file = {
        # pi-mcp-adapter 6.x reads ~/.pi/agent/mcp-adapter.json.
        # Keep every Nix-enabled server available through the mcp proxy.
        ".pi/agent/mcp-adapter.json".source = generatedMcpConfig;
        # Disable pi-web-access curator (no browser available — SSH/headless terminal)
        ".pi/web-search.json".text = builtins.toJSON { workflow = "auto-summary"; };
      };
    })
    (mkIf (cfg.enable && cfg.mcp.enable && cfg.agent.antigravity.enable) {
      home.file.".gemini/config/mcp_config.json".source = generatedAgyMcpConfig;
    })
    (mkIf cfg.enable {

      home.packages =
        with pkgs;
        (optionals cfg.agent.antigravity.enable [
          antigravity-cli
          bubblewrap
        ])
        ++ (optional cfg.agent.claude.enable claude-code)
        ++ [ pkgs.${namespace}.ketch ]
        ++ [ pkgs.${namespace}."fifo-proxy" ]
        # hypa — native mux/compression CLI behind the @hypabolic/pi-hypa
        # extension. The npm platform package it would otherwise fall back to
        # cannot run on NixOS (foreign interpreter); this build patches the
        # interpreter + RPATH (packages/hypa). Must be on PATH so the
        # extension's bare-`hypa` resolution and rewritten bash commands work.
        # x86_64-only for now (upstream arm64 tarball exists but is unpackaged);
        # `? hypa` guards aarch64 hosts like dcc-ex where the attr is absent.
        ++ (optionals (cfg.agent.pi-coding.enable && pkgs.${namespace} ? hypa) [
          pkgs.${namespace}.hypa
        ])
        ++ (optional cfg.mcp.enable pkgs.${namespace}.mcp-proxy-runner)
        ++ (optional cfg.mcp.enable pkgs.${namespace}.rea-agents)
        ++ (optional cfg.mcp.enable githubMcpWrapper)
        ++ (optional cfg.mcp.enable uv)
        ++ (optionals cfg.mcp.enable [
          poppler
          tesseract
          imagemagick
          exiftool
        ]);

      ${namespace} = {
        cli-apps.pi-coding = mkIf cfg.agent.pi-coding.enable {
          enable = true;

          # Default settings managed by Nix
          settings = {
            # Start new sessions on the local DGX Spark gateway.
            defaultProvider = "ai";
            defaultModel = "dgx-spark";
            # Always show thinking blocks — no hiding/collapsing.
            hideThinkingBlock = false;
            # pi-mcp-adapter replaces Pi's built-in MCP implementation. Disable
            # the built-in declaratively so the adapter does not try to mutate
            # the Nix-managed, read-only ~/.pi/agent/settings.json at startup.
            extensions = [ "-builtin:mcp" ];
            # Subtle tool backgrounds — near-invisible so boxes don't pop
            # Matches terminal background (#18181e on dark theme)
            toolPendingBg = "#18181e";
            toolSuccessBg = "#18181e";
            toolErrorBg = "#211818";
            toolTitle = "accent";
          };

          # Custom providers — listed here for /login, models auto-discovered by
          # remote-providers extension. A single stub model avoids pi registering
          # an empty stub that would conflict with dynamic discovery.
          models = {
            providers.ai = {
              baseUrl = "https://ai.taildeab2.ts.net/v1";
              api = "openai-completions";
              # Virtual key from sops (litellm_virtual_key). Resolved at request
              # time via "!command" — never in the nix store. Empty string until
              # the sops file carries the real key; the gateway ignores auth
              # until the master-key switch (homelab PR #218).
              apiKey = "!cat /run/secrets/litellm_virtual_key 2>/dev/null";
              modelOverrides.dgx-spark = glmReasoningOverride;
            };
            providers.ai-direct = {
              baseUrl = "http://ai-direct.taildeab2.ts.net/v1";
              api = "openai-completions";
              # Second LB to the same authenticated ai-proxy pods — same key.
              apiKey = "!cat /run/secrets/litellm_virtual_key 2>/dev/null";
              modelOverrides.dgx-spark = glmReasoningOverride;
            };
            providers.ai-test = {
              baseUrl = "http://ai-test.taildeab2.ts.net/v1";
              api = "openai-completions";
              # Unauthenticated canary test proxy (ai-proxy-test) — deliberately
              # no key; renamed from ai-gated 2026-10-20.
              modelOverrides.dgx-spark = glmReasoningOverride;
            };
            # astrolabe: disabled until local llama-server comes back up
            # providers.astrolabe = {
            #   baseUrl = "http://100.81.89.107:8080/v1";
            #   api = "openai-completions";
            #   reasoning = true;
            # };
          };
          # Permission gate extension - full spectrum trust levels
          extensions.permissions = {
            enable = true;
            text = builtins.readFile "${inputs.self}/modules/home/cli-apps/pi-coding-agent/extensions/permissions.ts";
          };

          # Dashboard footer - rich stats footer with TPS/TFT, trust, and peek status
          extensions.dashboard-footer = {
            enable = true;
            text = builtins.readFile "${inputs.self}/modules/home/cli-apps/pi-coding-agent/extensions/dashboard-footer.ts";
          };

          # Remote provider discovery - fetches /v1/models at startup for providers
          # configured in models.json without explicit model lists
          extensions.remote-providers = {
            enable = true;
            text = builtins.readFile "${inputs.self}/modules/home/cli-apps/pi-coding-agent/extensions/remote-providers.ts";
          };

          # Custom tool rendering; starts sessions with tool output expanded.
          extensions.tool-renderer = {
            enable = true;
            text = builtins.readFile "${inputs.self}/modules/home/cli-apps/pi-coding-agent/extensions/tool-renderer.ts";
          };

          # Non-blocking bash, background task manager & opt-out grind mode
          # (auto-backgrounds slow commands, Ctrl+Shift+B / /bg to detach,
          # /grind on by default to auto-recover on failures).
          extensions.background-tasks = {
            enable = true;
            text = builtins.readFile "${inputs.self}/modules/home/cli-apps/pi-coding-agent/extensions/background-tasks.ts";
          };

          # Lightweight workflow UX: todo checklist widget, ask_user, and /plan mode.
          extensions.workflow-ux = {
            enable = true;
            text = builtins.readFile "${inputs.self}/modules/home/cli-apps/pi-coding-agent/extensions/workflow-ux.ts";
          };

          # Antigravity-style one-line activity: collapses thinking blocks to a
          # summary line and drives the working loader with live activity
          # (/think toggles collapsed vs full thinking).
          extensions.activity-summary = {
            enable = true;
            text = builtins.readFile "${inputs.self}/modules/home/cli-apps/pi-coding-agent/extensions/activity-summary.ts";
          };

          # Pi packages from npm — pinned versions, auto-installed on startup
          packages = {
            pi-subagents = {
              enable = true;
              version = "0.81.0";
            };
            pi-web-access = {
              enable = true;
              version = "0.13.0";
            };
            context-mode = {
              enable = true;
              version = "1.0.169";
            };
            pi-mcp-adapter = {
              enable = true;
              # 6.x: pi-ai/pi-tui/typebox moved to peerDependencies (fixes the
              # "host-provided extension packages" warning) and coexists with
              # pi's builtin mcp extension (pi-builtin-mcp.ts). Still reads
              # ~/.pi/agent/mcp.json with directTools.
              version = "6.0.0";
            };
            "@hypabolic/pi-hypa" = {
              enable = true;
              # 1.0.x fixes: rewritten bash commands emitted a bare `hypa` name that
              # bash could not resolve when ~/.local/bin is not on PATH —
              # "line 1: hypa: command not found" (exit 127) on rewritten commands.
              # qualifyRewrittenHypaCommand now fully-qualifies the resolved binary.
              version = "1.0.8";
            };
          };
        };

        # omp (Oh My Pi) — parallel trial (OQ-0040). Mirrors the pi-coding block
        # above; extension sources are shared (same .ts files), MCP servers come
        # from the same `mcp.servers` single source of truth. omp covers
        # pi-subagents/pi-web-access/pi-mcp-adapter/crossbar natively, so no npm
        # packages are needed here — zero lockfiles in the omp path.
        cli-apps.omp = mkIf cfg.agent.omp.enable {
          enable = true;

          settings = {
            hideThinkingBlock = false;
            toolPendingBg = "#18181e";
            toolSuccessBg = "#18181e";
            toolErrorBg = "#211818";
            toolTitle = "accent";
            # Open on our self-hosted endpoint (same default as pi's
            # defaultModel = "dgx-spark"). Override per session with /model.
            modelRoles.default = "ai/dgx-spark";
            # Onboarding marker. home-manager rewrites config.yml from these
            # declared values on every switch; without setupVersion the
            # writable copy comes back with 0 and omp re-runs its setup
            # wizard (model/glyph/composer/theme) on every launch.
            setupVersion = 2;
            # Appearance picks from the wizard, kept declarative so a switch
            # does not wipe them back to defaults.
            theme.dark = "titanium";
            symbolPreset = "nerd";
            composer.shape = "band";
          };

          # Same providers as pi's models.json — GLM reasoning overrides ported
          # to YAML. omp has native LiteLLM discovery (unlike pi, which needed
          # the remote-providers.ts extension reading models.json), so each
          # provider gets `discovery.type: litellm`: on startup omp probes
          # /model_group/info → /v2/model/info → /model/info → /v1/model/info and
          # falls back to GET /v1/models, populating the model picker without
          # any explicit `models:` list. Verify with `omp models ai`.
          models = {
            providers.ai = {
              baseUrl = "https://ai.taildeab2.ts.net/v1";
              api = "openai-completions";
              # Same sops-backed virtual key as pi (see pi block above).
              apiKey = "!cat /run/secrets/litellm_virtual_key 2>/dev/null";
              discovery.type = "litellm";
              modelOverrides = ompDgxSparkOverrides;
            };
            providers.ai-direct = {
              baseUrl = "http://ai-direct.taildeab2.ts.net/v1";
              api = "openai-completions";
              # Second LB to the same authenticated ai-proxy pods — same key.
              apiKey = "!cat /run/secrets/litellm_virtual_key 2>/dev/null";
              discovery.type = "litellm";
              modelOverrides = ompDgxSparkOverrides;
            };
            providers.ai-test = {
              baseUrl = "http://ai-test.taildeab2.ts.net/v1";
              api = "openai-completions";
              # Unauthenticated canary test proxy (ai-proxy-test) — deliberately
              # no key; renamed from ai-gated 2026-10-20. `auth: none` is
              # required for omp to treat the keyless provider as available
              # (without it discovery still runs but the provider is hidden).
              auth = "none";
              discovery.type = "litellm";
              modelOverrides = ompDgxSparkOverrides;
            };
          };

          # Single source of truth: the same servers pi-mcp-adapter gets.
          # omp transports: stdio | http | sse (remote /sse → sse).
          mcp.servers = enabledServers;

          # Same extension sources as pi — omp rewrites @earendil-works/*
          # imports onto its bundled copies (extension-loading.md).
          extensions.permissions.text = builtins.readFile "${inputs.self}/modules/home/cli-apps/pi-coding-agent/extensions/permissions.ts";
          extensions.permissions.enable = true;
          extensions.dashboard-footer.text = builtins.readFile "${inputs.self}/modules/home/cli-apps/pi-coding-agent/extensions/dashboard-footer.ts";
          extensions.dashboard-footer.enable = true;
          # remote-providers.ts is pi-ONLY: it reads ~/.omp/agent/models.json
          # (doesn't exist here) and logs "[discovery] No models.json found"
          # on every omp start. omp's native `discovery.type: litellm` above
          # supersedes it.
          extensions.tool-renderer.text = builtins.readFile "${inputs.self}/modules/home/cli-apps/pi-coding-agent/extensions/tool-renderer.ts";
          extensions.tool-renderer.enable = true;
          # Dynamic dgx-spark thinking ladder: dgx-spark is a stable alias over
          # a wildcard deployment whose resident model swaps over time (1214,
          # 1017, V4.1, GLM-5.3, Ergo, ...). Static modelOverrides above stay
          # as the pre-probe baseline; this extension discovers the live
          # resident from /v1/models, probes its accepted efforts, and patches
          # the in-memory model objects. See DEC-0067 for the probe design.
          extensions.dgx-spark-thinking.text = builtins.readFile "${inputs.self}/modules/home/cli-apps/omp/extensions/dgx-spark-thinking.ts";
          extensions.dgx-spark-thinking.enable = true;

          # context-mode — npm pi-package that ships a NATIVE omp adapter
          # (package.json "omp" manifest; OQ-0040 follow-up). Loaded from the
          # store as a symlink so its relative imports resolve inside the
          # package; 2.x bundles use node:sqlite only (node >=24). Under omp
          # the ctx_* tools come via native MCP (server.mjs under nixpkgs
          # node) — pi keeps its own extension-based bridge and is untouched.
          extensions.context-mode = {
            enable = true;
            source = "${pkgs.${namespace}.context-mode}/omp/index.js";
          };

          mcp.extraServers.context-mode = {
            enable = true;
            type = "stdio";
            command = "${pkgs.bun}/bin/bun";
            args = [ "${pkgs.${namespace}.context-mode}/server.mjs" ];
          };

          # 2.x ships 3 skills (ctx-doctor/ctx-stats/ctx-upgrade; ctx-index,
          # ctx-search etc. became MCP tools). ctx-upgrade is an
          # npm-imperative flow (no-op on NixOS); kept so the agent doesn't
          # invent its own upgrade path.
          skills =
            lib.genAttrs
              [
                "ctx-doctor"
                "ctx-stats"
                "ctx-upgrade"
              ]
              (name: {
                enable = true;
                source = "${pkgs.${namespace}.context-mode}/skills/${name}";
              });
        };

      };

      # FIFO queue proxy — serializes cheapestinference requests to 1 at a time
      systemd.user.services.fifo-proxy = {
        Unit = {
          Description = "FIFO queue proxy for cheapestinference API";
          After = [ "network-online.target" ];
          Wants = [ "network-online.target" ];
        };

        Service = {
          Type = "simple";
          ExecStart = "${(pkgs.${namespace}."fifo-proxy")}/bin/fifo-proxy";
          Restart = "always";
          RestartSec = 3;
          TimeoutStopSec = 10;
        };

        Install = {
          WantedBy = [ "default.target" ];
        };
      };
    })
  ];
}
