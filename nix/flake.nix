{
  description = "Micronaut Framework benchmark infra";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    disko.url = "github:nix-community/disko";
    disko.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = { nixpkgs, disko, ... }:
  let
    lib = nixpkgs.lib;
    supportedSystems = [ "x86_64-linux" "aarch64-linux" ];
    suiteModules = import ./suites;
    runModules = [
      ./system/benchmark-bootstrap.nix
      ./system/run.nix
    ];
    evalSuite = suiteName: suiteModule: lib.evalModules {
      specialArgs = { inherit suiteName; };
      modules = [ ./suites/module.nix ./hyperfoil-definitions.nix suiteModule ];
    };
    evaluatedSuites = lib.mapAttrs evalSuite suiteModules;

    optionalAttrs = attrs: lib.filterAttrs (_: value: value != null) attrs;
    requestMetadata = request: optionalAttrs {
      inherit (request) name method uri host requestType requestHeaders requestBody responseBody responseMatchingMode;
    };
    # Open-model protocols keep their existing metadata; only closed-loop protocols record clients.
    protocolMetadata = protocol: if protocol.clients == null then removeAttrs protocol [ "clients" ] else protocol;
    evaluateRun = suiteName: suite: runName: runModule: extraModules:
      let
        configurationName = "${suiteName}-${runName}";
        system = lib.nixosSystem {
          system = "x86_64-linux";
          modules = [ disko.nixosModules.disko ] ++ runModules ++ [
            { imports = suite.config.benchmark.suite.runModules; }
            { benchmark.run.name = runName; }
            runModule
          ] ++ extraModules;
        };
        cfg = system.config.benchmark;
      in {
        inherit configurationName runModule runName suite suiteName system extraModules;
        trainingCase = null;
        metadata = {
          name = "${suiteName}-${cfg.run.name}";
          selector = runName;
          type = cfg.sut.metadata.type;
          parameters = cfg.sut.metadata.parameters;
          profiling = if cfg.sut.metadata.profiling == null then null else optionalAttrs cfg.sut.metadata.profiling;
        };
      };
    # The probe supplies logical run metadata only. Its native-PGO package is never
    # built: every deployable variant below receives its own training dependency.
    expandRun = suiteName: suite: runName: runModule:
      let
        probe = evaluateRun suiteName suite runName runModule [ ];
        isPgo = probe.system.config.benchmark.sut.runtime == "native-pgo";
        localBenchmark = import ./local-benchmark.nix {
          inherit lib;
          pkgs = import nixpkgs { system = "x86_64-linux"; config.allowUnfree = true; };
        };
        cases = lib.mapAttrs (protocolName: protocol: lib.listToAttrs (map (request:
          let
            variantName = "${runName}-${protocolName}-${request.name}";
            profile = localBenchmark.trainingProfile {
              inherit suite runName runModule request protocol;
              name = "${suiteName}-${variantName}";
            };
            variant = evaluateRun suiteName suite variantName runModule [
              { benchmark.sut.pgoProfile = profile; }
            ];
          in lib.nameValuePair request.name (if isPgo then variant // {
            trainingCase = { inherit request protocol; };
          } else probe)
        ) suite.config.benchmark.suite.documents)) suite.config.benchmark.suite.resolvedProtocols;
      in
      assert lib.assertMsg (probe.system.config.benchmark.sut.runtime != "native-pgo-instrument")
        "native-pgo-instrument is reserved for build-time training; select native-pgo for ${suiteName}-${runName}.";
      probe // {
        variants = if isPgo then lib.concatMap lib.attrValues (lib.attrValues cases) else [ probe ];
        metadata = probe.metadata // {
          nixosConfigurations = lib.mapAttrs (_: documents:
            lib.mapAttrs (_: run: run.configurationName) documents) cases;
        };
      };
    evaluatedSuiteRuns = lib.mapAttrs (suiteName: suite:
      lib.mapAttrs (runName: runModule: expandRun suiteName suite runName runModule)
        suite.config.benchmark.suite.runs
    ) evaluatedSuites;
    suiteRuns = lib.concatMap (run: run.variants)
      (lib.concatMap lib.attrValues (lib.attrValues evaluatedSuiteRuns));
    metadataSuites = lib.mapAttrs (suiteName: suite:
      let
        suiteConfig = suite.config.benchmark.suite;
      in {
        runs = map (run: run.metadata) (lib.attrValues evaluatedSuiteRuns.${suiteName});
        documents = map requestMetadata suiteConfig.documents;
        statusRequest = requestMetadata suiteConfig.statusRequest;
        protocols = lib.mapAttrs (_: protocolMetadata) suiteConfig.resolvedProtocols;
        benchmarkDefinitions = suite.config.benchmark.hyperfoil.definitions;
      }
    ) evaluatedSuites;

    roles = [
      { name = "benchmark-server"; packageName = "benchmark-bootstrap"; definition = ./system/benchmark-bootstrap.nix; activatable = true; }
      { name = "relay-server"; definition = ./system/relay-server.nix; activatable = true; }
      { name = "hyperfoil-agent"; definition = ./system/hyperfoil-agent.nix; activatable = true; }
      { name = "hyperfoil-controller"; definition = ./system/hyperfoil-controller.nix; activatable = true; }
      { name = "nginx"; definition = ./system/nginx.nix; activatable = false; }
      { name = "postgresql"; definition = ./system/postgresql.nix; activatable = false; }
    ];
    mkHost = { system, definition }: lib.nixosSystem {
      inherit system;
      modules = [ disko.nixosModules.disko definition ];
    };
    mkOciBootstrapImage = system: lib.nixosSystem {
      inherit system;
      modules = [ ./system/oci-bootstrap.nix ];
    };
    ociBootstrapImage = system: (mkOciBootstrapImage system).config.system.build.image;
    relayAgent = system: (mkHost {
      inherit system;
      definition = ./system/relay-server.nix;
    }).config.system.build.relay-agent;
    maintenanceSut = system: name: runtime:
      (lib.nixosSystem {
        inherit system;
        modules = [ ./system/run.nix { imports = [ (../sut + "/${name}") ]; benchmark.sut.runtime = runtime; } ];
      }).config.benchmark.sut.package;
    roleMetadata = role: (mkHost {
      system = "x86_64-linux";
      definition = role.definition;
    }).config.benchmark.oci.instance;
    rolesWithMetadata = map (role: role // { instance = roleMetadata role; }) roles;
    duplicateNames = names: lib.unique (lib.filter (name: lib.count (candidate: candidate == name) names > 1) names);

    metadataAssertions =
      let
        roleNames = map (role: role.name) rolesWithMetadata;
        duplicateRunNames = lib.concatMap (runs: duplicateNames (map (run: run.metadata.name) (lib.attrValues runs))) (lib.attrValues evaluatedSuiteRuns);
        configurationNames = map (run: run.configurationName) suiteRuns;
        roleOutputNames = map (role: "${role.packageName or role.name}-system") (lib.filter (role: role.activatable) rolesWithMetadata);
        outputNames = roleOutputNames ++ map (run: "${run.configurationName}-system") suiteRuns;
        invalidRoles = lib.filter (role:
          role.instance.shape == ""
          || role.instance.ocpus <= 0
          || role.instance.memoryInGb <= 0
          || (role.instance.diskPerformanceUnits != null && role.instance.diskPerformanceUnits < 0)
          || (role.activatable && role.instance.platform == null)
        ) rolesWithMetadata;
        profiledNativeRuns = lib.filter (run:
          run.system.config.benchmark.profiling.enable && run.system.config.benchmark.sut.runtimeInfo.isNative
        ) suiteRuns;
        profiledNonNativeRuns = lib.filter (run:
          run.system.config.benchmark.profiling.enable && !run.system.config.benchmark.sut.runtimeInfo.isNative
        ) suiteRuns;
        pySpyRuns = lib.filter (run:
          run.system.config.benchmark.profiling.enable
          && run.system.config.benchmark.sut.metadata.profiling.tool == "py-spy"
        ) suiteRuns;
      in
      assert lib.assertMsg (duplicateNames roleNames == [ ]) "Duplicate OCI instance metadata names: ${lib.concatStringsSep ", " (duplicateNames roleNames)}";
      assert lib.assertMsg (duplicateRunNames == [ ]) "Duplicate suite-local run names: ${lib.concatStringsSep ", " duplicateRunNames}";
      assert lib.assertMsg (duplicateNames configurationNames == [ ]) "Duplicate generated NixOS configuration names: ${lib.concatStringsSep ", " (duplicateNames configurationNames)}";
      assert lib.assertMsg (duplicateNames outputNames == [ ]) "Duplicate package output names: ${lib.concatStringsSep ", " (duplicateNames outputNames)}";
      assert lib.assertMsg (invalidRoles == [ ]) "Malformed OCI instance metadata for: ${lib.concatStringsSep ", " (map (role: role.name) invalidRoles)}";
      assert lib.assertMsg (builtins.all (suite: builtins.isList suite.runs && builtins.isList suite.documents && builtins.isAttrs suite.protocols && builtins.isAttrs suite.statusRequest) (lib.attrValues metadataSuites)) "Benchmark metadata has the suite schema expected by the load generator";
      assert lib.assertMsg (builtins.all (run: run.system.config.benchmark.sut.runtimeInfo.keepDebugSymbols && lib.all (argument: lib.elem argument run.system.config.benchmark.sut.runtimeInfo.nativeImageArgs) [ "-g" "-H:+PreserveFramePointer" "-H:-DeleteLocalSymbols" ]) profiledNativeRuns) "Profiled native runs must retain native-image debug symbols, frame pointers, and local symbols.";
      assert lib.assertMsg (builtins.all (run: run.metadata.profiling.injectedArtifact == "profile.jit.data" && run.metadata.profiling.symbolDirectory == "profile-symbols") profiledNativeRuns) "Profiled native runs must publish injected perf data and symbol-directory metadata.";
      assert lib.assertMsg (builtins.all (run: lib.attrNames run.metadata.profiling == [ "artifact" "tool" ]) profiledNonNativeRuns) "JFR and py-spy profiling metadata must retain its existing schema.";
      assert lib.assertMsg (builtins.all (run: run.system.config.systemd.services.sut.serviceConfig.KillSignal == "SIGINT") pySpyRuns) "Python py-spy profiling runs must stop with SIGINT.";
      true;

    instanceTypes = lib.listToAttrs (map (role: lib.nameValuePair role.name role.instance) rolesWithMetadata);
    benchmarkDefinitionsPackage = system:
      let
        pkgs = import nixpkgs { inherit system; };
        yaml = pkgs.formats.yaml { };
      in pkgs.linkFarm "benchmark-definitions" (lib.flatten (lib.mapAttrsToList (suiteName: suite:
        lib.flatten (lib.mapAttrsToList (protocolName: documents:
          lib.mapAttrsToList (documentName: definition: {
            name = "${suiteName}/${protocolName}/${documentName}/normal.yaml";
            path = yaml.generate "${suiteName}-${protocolName}-${documentName}-normal.yaml" definition;
          }) documents
        ) suite.benchmarkDefinitions)
      ) metadataSuites));
    benchmarkMetadata = { suites = lib.mapAttrs (_: suite: removeAttrs suite [ "benchmarkDefinitions" ]) metadataSuites; inherit instanceTypes; };
    metadataPackage = system: name: value: (import nixpkgs { inherit system; }).writeTextFile {
      inherit name;
      text = builtins.toJSON value;
    };
    localSmokeTests = import ./smoke-tests.nix {
      inherit nixpkgs lib evaluatedSuites evaluatedSuiteRuns expandRun;
    };
    rolePackage = role: lib.nameValuePair "${role.packageName or role.name}-system" (mkHost {
      system = role.instance.platform;
      definition = role.definition;
    }).config.system.build.toplevel;
    runPackage = run: lib.nameValuePair "${run.configurationName}-system" run.system.config.system.build.toplevel;
    infrastructureFor = system: {
      metadata = metadataPackage system "benchmark-infrastructure.json" {
        inherit instanceTypes;
        kernel = toString (mkHost { system = "x86_64-linux"; definition = ./system/benchmark-bootstrap.nix; }).config.boot.kernelPackages.kernel;
      };
      systems = lib.listToAttrs (map rolePackage (lib.filter (role: role.activatable && role.instance.platform == system) rolesWithMetadata));
      bootstrapImage = ociBootstrapImage system;
    };
    packagesFor = system:
      let
        pkgs = import nixpkgs { inherit system; };
        activatableRoles = lib.filter (role: role.activatable && role.instance.platform == system) rolesWithMetadata;
        systemRuns = lib.filter (run: run.system.pkgs.system == system) suiteRuns;
      in
      assert metadataAssertions;
      {
        benchmark-tls = import ./tls.nix { inherit pkgs; };
        profiling-perf = pkgs.linuxPackages.perf;
        jfr-query = import ./jfr-query { inherit pkgs; };
        oci-bootstrap-image = ociBootstrapImage system;
        benchmark-metadata = metadataPackage system "benchmark-metadata.json" (benchmarkMetadata // { benchmarkDefinitions = benchmarkDefinitionsPackage system; });
        benchmark-definitions = benchmarkDefinitionsPackage system;
        relay-agent = relayAgent system;
        update-dependencies = pkgs.writeShellApplication {
          name = "update-dependencies";
          inheritPath = false;
          runtimeInputs = [ pkgs.nix pkgs.gitMinimal pkgs.ripgrep pkgs.perl pkgs.gawk pkgs.coreutils ];
          text = builtins.readFile ./update-dependencies;
        };
        update-micronaut-framework = maintenanceSut system "micronaut-framework" "native";
        update-pure-netty = maintenanceSut system "pure-netty" "hotspot";
        update-quarkus = maintenanceSut system "quarkus" "native";
        update-vertx = maintenanceSut system "vertx" "hotspot";
        update-helidon-nima = maintenanceSut system "helidon-nima" "hotspot";
        update-spring-boot = maintenanceSut system "spring-boot" "hotspot";
        update-pyronaut = (maintenanceSut system "pyronaut" "hotspot").pyronaut;
      }
      // lib.listToAttrs (map rolePackage activatableRoles)
      // lib.listToAttrs (map runPackage systemRuns);
    mkExperiment = { suite, run, protocol, document, rate ? null,
                     warmupDuration ? null, benchmarkDuration ? null, full ? false,
                     preset ? "quick", search ? { } }:
      let
        selectedSuite = evaluatedSuites.${suite};
        selectedRun = evaluatedSuiteRuns.${suite}.${run};
        request = lib.findFirst (r: r.name == document)
          (throw "Unknown document ${document}") selectedSuite.config.benchmark.suite.documents;
        baseProtocol = selectedSuite.config.benchmark.suite.resolvedProtocols.${protocol};
        closedLoop = baseProtocol.clients != null;
        adaptive = !full && rate == null && !closedLoop;
        thorough = preset == "thorough";
        effectiveWarmup = if warmupDuration != null then warmupDuration else if adaptive && thorough then "180s" else "60s";
        effectiveDuration = if benchmarkDuration != null then benchmarkDuration else if !adaptive then "60s" else if thorough then "45s" else "15s";
        searchSettings = {
          startRate = lib.foldl' lib.min (lib.head baseProtocol.ops) baseProtocol.ops;
          maxRate = 300000;
          discoveryDuration = if thorough then "15s" else "10s";
          discoveryRampDuration = "5s";
          discoveryStep = 25;
          validationStep = if thorough then 2 else 5;
          repetitions = if thorough then 2 else 1;
        } // search // {
          inherit preset;
          warmupDuration = effectiveWarmup;
          validationDuration = effectiveDuration;
          inherit (selectedSuite.config.benchmark.hyperfoil) sessionLimitFactor;
        };
        effectiveProtocol = baseProtocol // lib.optionalAttrs (!full && !closedLoop) {
          ops = [ (if adaptive then searchSettings.startRate else rate) ];
        };
        configuration = selectedRun.metadata.nixosConfigurations.${protocol}.${document};
        selectedSystem = lib.findFirst (r: r.configurationName == configuration)
          (throw "Missing system ${configuration}") selectedRun.variants;
        pkgs = selectedSystem.system.pkgs;
        profiling = selectedRun.metadata.profiling;
        artifacts = if profiling == null then [ ] else [
          { remote = "/var/lib/sut/${profiling.artifact}"; path = profiling.artifact; directory = false; }
        ] ++ lib.optionals (profiling ? injectedArtifact) [
          { remote = "/var/lib/sut/${profiling.injectedArtifact}"; path = profiling.injectedArtifact; directory = false; }
          { remote = "/var/lib/sut/${profiling.symbolDirectory}"; path = profiling.symbolDirectory; directory = true; }
        ];
        workload = if full then selectedSuite.config.benchmark.hyperfoil.definitions.${protocol}.${document}
          else (import ./render-hyperfoil.nix { inherit lib; }) {
            mode = "normal";
            protocol = effectiveProtocol;
            inherit request;
            target = {
              httpUrl = "http://10.0.0.2"; httpAuthority = "10.0.0.2"; httpPort = 8080;
              httpsUrl = "https://10.0.0.2"; httpsAuthority = "10.0.0.2"; httpsPort = 8443;
            };
            settings = {
              warmupDuration = effectiveWarmup;
              benchmarkDuration = effectiveDuration;
              inherit (selectedSuite.config.benchmark.hyperfoil) warmupUsers sessionLimitFactor;
            };
          };
        json = name: value: pkgs.writeText name (builtins.toJSON value);
      in
      assert lib.assertMsg (full || adaptive || closedLoop || (builtins.isInt rate && rate > 0)) "Fixed experiments require a positive request rate";
      assert lib.assertMsg (!closedLoop || (rate == null && search == { }))
        "Protocol ${protocol} runs a fixed number of closed-loop clients; rate and search settings do not apply";
      assert lib.assertMsg (builtins.elem preset [ "quick" "thorough" ]) "Unknown throughput preset";
      assert lib.assertMsg (builtins.match "^[1-9][0-9]*(s|m|h)$" effectiveWarmup != null
        && builtins.match "^[1-9][0-9]*(s|m|h)$" effectiveDuration != null) "Invalid experiment duration";
      pkgs.linkFarm "benchmark-experiment" ([
        # Analysis tooling is part of the retained closure, independent of a checkout.
        { name = "system"; path = selectedSystem.system.config.system.build.toplevel; }
        { name = "hyperfoil.yaml"; path = (pkgs.formats.yaml { }).generate "hyperfoil.yaml" workload; }
        { name = "artifacts.json"; path = json "artifacts.json" artifacts; }
        { name = "requirements.json"; path = json "requirements.json" {
            version = 1;
            instanceType = instanceTypes.benchmark-server;
            kernel = toString selectedSystem.system.config.boot.kernelPackages.kernel;
            attachments = selectedSuite.config.benchmark.suite.attachments;
          }; }
        { name = "metadata.json"; path = json "metadata.json" {
            name = "${suite}-${run}-${protocol}-${document}";
            benchmarkMode = if adaptive then "throughput" else if closedLoop then "closed-loop" else "fixed";
            inherit (selectedRun.metadata) type parameters profiling;
            profileCoverage = if profiling == null then "none" else "process-lifetime";
            load = {
              name = "${protocol}-${document}";
              protocol = protocolMetadata effectiveProtocol;
              definition = requestMetadata request;
            };
            sutSpecs = instanceTypes.benchmark-server;
          }; }
      ] ++ lib.optional adaptive { name = "search.json"; path = json "search.json" searchSettings; }
      ++ lib.optional (profiling != null && profiling.tool == "perf") {
        name = "perf"; path = pkgs.linuxPackages.perf;
      });
  in {
    lib = {
      inherit mkExperiment;
      catalog = assert metadataAssertions; benchmarkMetadata;
      # This namespace never evaluates suites or SUTs, even while they are being edited.
      infrastructure = lib.genAttrs supportedSystems infrastructureFor;
    };
    packages = lib.genAttrs supportedSystems packagesFor;
    checks = lib.genAttrs supportedSystems (system: {
      benchmark-suite-shape = metadataPackage system "benchmark-suite-shape.json" benchmarkMetadata;
    } // lib.optionalAttrs (system == "x86_64-linux") (localSmokeTests system));
  };
}
