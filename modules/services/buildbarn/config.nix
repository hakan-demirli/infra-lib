{ lib }:
let
  ports = import ../../lib/buildbarn-ports.nix;

  MiB = 1024 * 1024;
  GiB = 1024 * MiB;
  maximumMessageSizeBytes = 16 * MiB;
  allow = {
    allow = { };
  };

  global = port: {
    diagnosticsHttpServer = {
      httpServers = [
        {
          listenAddresses = [ ":${toString port}" ];
          authenticationPolicy = allow;
        }
      ];
      enablePrometheus = true;
      enablePprof = false;
      enableActiveSpans = false;
    };
  };

  grpcServer = address: {
    listenAddresses = [ address ];
    authenticationPolicy = allow;
  };

  grpcBackend = address: {
    grpc = {
      client.address = address;
      enableCompression = true;
    };
  };

  storageBackend =
    storageHosts:
    let
      backends = map (host: grpcBackend "${host}:${toString ports.storage}") storageHosts;
    in
    if lib.length backends == 1 then
      lib.head backends
    else
      {
        mirrored = {
          backendA = lib.elemAt backends 0;
          backendB = lib.elemAt backends 1;
          replicatorAToB.local = { };
          replicatorBToA.local = { };
        };
      };

  cache = size: {
    cacheSize = size;
    cacheDuration = "60s";
    cacheReplacementPolicy = "LEAST_RECENTLY_USED";
  };

  remoteBlobstore = storageHosts: {
    chunkStorage = storageBackend storageHosts;
    chunkMappingStorage.chunkMappingValidating.backend = storageBackend storageHosts;
    cdcParameterCache = cache 1000;
    actionCache.completenessChecking = {
      backend = storageBackend storageHosts;
      maximumTotalTreeSizeBytes = 64 * MiB;
    };
    fileSystemAccessCache = storageBackend storageHosts;
  };

  localStore =
    {
      directory,
      blockBytes,
      keyLocationMapBytes,
      newBlocks ? 1,
    }:
    {
      local = {
        keyLocationMap = {
          onBlockDevice.file = {
            path = "${directory}/key_location_map";
            sizeBytes = keyLocationMapBytes;
          };
          maximumGetAttempts = 16;
          maximumPutAttempts = 64;
        };
        oldBlocks = 8;
        currentBlocks = 24;
        inherit newBlocks;
        blocksOnBlockDevice = {
          source.file = {
            path = "${directory}/blocks";
            sizeBytes = blockBytes;
          };
          spareBlocks = 3;
        };
        persistent = {
          stateDirectoryPath = "${directory}/persistent_state";
          minimumEpochInterval = "300s";
        };
      };
    };

  platform = properties: {
    properties = lib.mapAttrsToList (name: value: { inherit name value; }) properties;
  };
in
{
  storeDirectories = [
    "cs"
    "cms"
    "ac"
    "fsac"
  ];

  imageOf =
    name: storePath:
    "${name}@${builtins.substring 0 32 (baseNameOf (builtins.unsafeDiscardStringContext storePath))}";

  storage =
    { directory, sizeGiB }:
    {
      grpcServers = [ (grpcServer ":${toString ports.storage}") ];
      inherit maximumMessageSizeBytes;
      global = global ports.diagnostics.storage;
      supportedCompressors = [ "ZSTD" ];
      contentAddressableStorageServer = {
        contentAddressableStorage = {
          chunkStorage.local =
            (localStore {
              directory = "${directory}/cs";
              blockBytes = sizeGiB * GiB;
              keyLocationMapBytes = lib.max (64 * MiB) (sizeGiB * MiB);
              newBlocks = 3;
            }).local
            // {
              chunkingParameters = {
                minChunkSizeBytes = 256 * 1024;
                horizonSizeBytes = 8 * 256 * 1024;
              };
            };
          chunkMappingStorage = localStore {
            directory = "${directory}/cms";
            blockBytes = lib.max (256 * MiB) (sizeGiB * 4 * MiB);
            keyLocationMapBytes = 32 * MiB;
          };
        };
        getAuthorizer = allow;
        putAuthorizer = allow;
        findMissingAuthorizer = allow;
        maximumChunkCount = 100000;
      };
      actionCache = {
        backend = localStore {
          directory = "${directory}/ac";
          blockBytes = 256 * MiB;
          keyLocationMapBytes = 16 * MiB;
        };
        getAuthorizer = allow;
        putAuthorizer = allow;
      };
      fileSystemAccessCache = {
        backend = localStore {
          directory = "${directory}/fsac";
          blockBytes = 64 * MiB;
          keyLocationMapBytes = 4 * MiB;
        };
        getAuthorizer = allow;
        putAuthorizer = allow;
      };
    };

  frontend =
    { storageHosts, schedulerHost }:
    let
      remote = remoteBlobstore storageHosts;
    in
    {
      grpcServers = [ (grpcServer ":${toString ports.frontend}") ];
      schedulers."".endpoint = {
        address = "${schedulerHost}:${toString ports.schedulerClients}";
        addMetadataJmespathExpression.expression = ''
          {
            "build.bazel.remote.execution.v2.requestmetadata-bin": incomingGRPCMetadata."build.bazel.remote.execution.v2.requestmetadata-bin"
          }
        '';
      };
      inherit maximumMessageSizeBytes;
      global = global ports.diagnostics.frontend;
      supportedCompressors = [ "ZSTD" ];
      contentAddressableStorageServer = {
        contentAddressableStorage = {
          chunkStorage.existenceCaching = {
            backend = remote.chunkStorage;
            existenceCache = cache 1000000;
          };
          chunkMappingStorage.existenceCaching = {
            backend = remote.chunkMappingStorage;
            existenceCache = cache 1000000;
          };
          inherit (remote) cdcParameterCache;
        };
        getAuthorizer = allow;
        putAuthorizer = allow;
        findMissingAuthorizer = allow;
        maximumChunkCount = 100000;
      };
      actionCache = {
        backend = remote.actionCache;
        getAuthorizer = allow;
        putAuthorizer = allow;
      };
      fileSystemAccessCache = {
        backend = remote.fileSystemAccessCache;
        getAuthorizer = allow;
        putAuthorizer = allow;
      };
      executeAuthorizer = allow;
    };

  scheduler =
    { storageHosts }:
    let
      remote = remoteBlobstore storageHosts;
    in
    {
      clientGrpcServers = [ (grpcServer ":${toString ports.schedulerClients}") ];
      workerGrpcServers = [ (grpcServer ":${toString ports.schedulerWorkers}") ];
      buildQueueStateGrpcServers = [ (grpcServer "127.0.0.1:${toString ports.buildQueueState}") ];
      contentAddressableStorage = {
        inherit (remote) chunkStorage chunkMappingStorage cdcParameterCache;
      };
      inherit maximumMessageSizeBytes;
      global = global ports.diagnostics.scheduler;
      executeAuthorizer = allow;
      modifyDrainsAuthorizer = allow;
      killOperationsAuthorizer = allow;
      synchronizeAuthorizer = allow;
      actionRouter.remote = {
        grpcClient.address = "127.0.0.1:${toString ports.router}";
        initialSizeClassAnalyzer = {
          defaultExecutionTimeout = "1800s";
          maximumExecutionTimeout = "7200s";
        };
      };
      platformQueueWithNoWorkersTimeout = "900s";
    };

  worker =
    {
      storageHosts,
      schedulerHost,
      directory,
      runnerSocket,
      workerName,
      slots,
      cacheGiB,
      images,
      affinitySlots,
    }:
    let
      remote = remoteBlobstore storageHosts;
      runner = image: toolchainPath: properties: concurrency: pool: {
        endpoint.address = "unix://${runnerSocket}";
        inherit concurrency;
        instanceNamePrefix = "";
        platform = platform (
          {
            OSFamily = "linux";
            container-image = image;
          }
          // properties
        );
        workerId = {
          host = workerName;
          inherit pool;
        };
        environmentVariables.PATH = "${toolchainPath}/bin";
      };
    in
    {
      blobstore = {
        inherit (remote) actionCache;
        contentAddressableStorage = {
          inherit (remote) chunkStorage chunkMappingStorage cdcParameterCache;
        };
      };
      inherit maximumMessageSizeBytes;
      scheduler.address = "${schedulerHost}:${toString ports.schedulerWorkers}";
      global = global ports.diagnostics.worker;
      buildDirectories = [
        {
          native = {
            buildDirectoryPath = "${directory}/build";
            cacheDirectoryPath = "${directory}/cache";
            maximumCacheFileCount = 100000;
            maximumCacheSizeBytes = cacheGiB * GiB;
            cacheReplacementPolicy = "LEAST_RECENTLY_USED";
          };
          runners = lib.concatLists (
            lib.mapAttrsToList (
              image: toolchainPath:
              [ (runner image toolchainPath { } slots "shared") ]
              ++ lib.optional (affinitySlots > 0) (
                runner image toolchainPath { host = workerName; } affinitySlots "affinity"
              )
            ) images
          );
        }
      ];
      inputDownloadConcurrency = 16;
      outputUploadConcurrency = 16;
      directoryCache = {
        maximumCount = 10000;
        maximumSizeBytes = 16 * MiB;
        cacheReplacementPolicy = "LEAST_RECENTLY_USED";
      };
    };

  runner =
    { directory, runnerSocket }:
    {
      buildDirectoryPath = "${directory}/build";
      global = global ports.diagnostics.runner;
      grpcServers = [
        {
          listenPaths = [ runnerSocket ];
          authenticationPolicy = allow;
        }
      ];
    };
}
