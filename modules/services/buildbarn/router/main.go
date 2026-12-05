// bb_affinity_router is a Buildbarn remote action router. It sends actions that
// set BUILDBARN_AFFINITY_KEY to the worker host that keeps their state.
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	remoteexecution "github.com/bazelbuild/remote-apis/build/bazel/remote/execution/v2"
	"github.com/buildbarn/bb-remote-execution/pkg/proto/remoteactionrouter"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/anypb"
)

const (
	affinityVariable = "BUILDBARN_AFFINITY_KEY"
	affinityProperty = "host"
	loadSampleMaxAge = 5 * time.Second
	unknownLoad      = 1e9
)

type workerHost struct {
	name    string
	threads float64
}

type loadSample struct {
	perThread float64
	at        time.Time
}

type router struct {
	remoteactionrouter.UnimplementedActionRouterServer

	cas          remoteexecution.ContentAddressableStorageClient
	hosts        []workerHost
	exporterPort int
	domain       string
	statePath    string
	moveAbove    float64
	moveBelow    float64
	httpClient   http.Client

	mu    sync.Mutex
	homes map[string]string
	loads map[string]loadSample
}

func (r *router) RouteAction(ctx context.Context, req *remoteactionrouter.RouteActionRequest) (*remoteactionrouter.RouteActionResponse, error) {
	action, ok := proto.Clone(req.GetAction()).(*remoteexecution.Action)
	if !ok || action == nil {
		return nil, status.Error(codes.InvalidArgument, "request contains no action")
	}

	command, err := r.fetchCommand(ctx, req)
	if err != nil {
		return nil, err
	}

	platform := action.GetPlatform()
	if len(platform.GetProperties()) == 0 {
		platform = command.GetPlatform()
	}
	properties := append([]*remoteexecution.Platform_Property(nil), platform.GetProperties()...)

	if key := affinityKey(command); key != "" {
		properties = append(properties, &remoteexecution.Platform_Property{Name: affinityProperty, Value: r.home(key)})
		action.DoNotCache = true
	}

	sort.Slice(properties, func(i, j int) bool {
		if properties[i].Name != properties[j].Name {
			return properties[i].Name < properties[j].Name
		}
		return properties[i].Value < properties[j].Value
	})
	action.Platform = &remoteexecution.Platform{Properties: properties}

	invocationKey, err := anypb.New(&remoteexecution.RequestMetadata{
		ToolInvocationId: req.GetRequestMetadata().GetToolInvocationId(),
	})
	if err != nil {
		return nil, status.Errorf(codes.Internal, "invocation key: %v", err)
	}
	return &remoteactionrouter.RouteActionResponse{
		Action:         action,
		InvocationKeys: []*anypb.Any{invocationKey},
	}, nil
}

func (r *router) fetchCommand(ctx context.Context, req *remoteactionrouter.RouteActionRequest) (*remoteexecution.Command, error) {
	digest := req.GetAction().GetCommandDigest()
	response, err := r.cas.BatchReadBlobs(ctx, &remoteexecution.BatchReadBlobsRequest{
		InstanceName:   req.GetInstanceName(),
		Digests:        []*remoteexecution.Digest{digest},
		DigestFunction: req.GetDigestFunction(),
	})
	if err != nil {
		return nil, status.Errorf(codes.Unavailable, "read command %v: %v", digest, err)
	}
	if len(response.GetResponses()) != 1 {
		return nil, status.Errorf(codes.Internal, "read command %v: got %d responses", digest, len(response.GetResponses()))
	}
	blob := response.GetResponses()[0]
	if code := status.FromProto(blob.GetStatus()).Code(); code != codes.OK {
		return nil, status.Errorf(codes.FailedPrecondition, "read command %v: %v", digest, code)
	}
	var command remoteexecution.Command
	if err := proto.Unmarshal(blob.GetData(), &command); err != nil {
		return nil, status.Errorf(codes.InvalidArgument, "parse command %v: %v", digest, err)
	}
	return &command, nil
}

func affinityKey(command *remoteexecution.Command) string {
	for _, variable := range command.GetEnvironmentVariables() {
		if variable.GetName() == affinityVariable {
			return variable.GetValue()
		}
	}
	return ""
}

func (r *router) home(key string) string {
	r.mu.Lock()
	defer r.mu.Unlock()

	best, bestLoad := r.leastLoaded()
	current, known := r.homes[key]
	switch {
	case !known:
		log.Printf("affinity %s: new home %s (load per thread %.2f)", key, best, bestLoad)
	case !r.isWorker(current):
		log.Printf("affinity %s: home %s is no longer a worker, new home %s", key, current, best)
	case current != best && r.load(current) > r.moveAbove && bestLoad < r.moveBelow:
		log.Printf("affinity %s: move %s -> %s (load per thread %.2f -> %.2f)", key, current, best, r.load(current), bestLoad)
	default:
		return current
	}
	r.homes[key] = best
	if err := r.save(); err != nil {
		log.Printf("save homes: %v", err)
	}
	return best
}

func (r *router) isWorker(name string) bool {
	for _, h := range r.hosts {
		if h.name == name {
			return true
		}
	}
	return false
}

func (r *router) leastLoaded() (string, float64) {
	best, bestLoad := r.hosts[0].name, r.load(r.hosts[0].name)
	for _, h := range r.hosts[1:] {
		if l := r.load(h.name); l < bestLoad {
			best, bestLoad = h.name, l
		}
	}
	return best, bestLoad
}

func (r *router) load(name string) float64 {
	if s, ok := r.loads[name]; ok && time.Since(s.at) < loadSampleMaxAge {
		return s.perThread
	}
	perThread := unknownLoad
	for _, h := range r.hosts {
		if h.name != name {
			continue
		}
		address := name
		if r.domain != "" {
			address += "." + r.domain
		}
		load, err := r.scrapeLoad1(fmt.Sprintf("http://%s:%d/metrics", address, r.exporterPort))
		if err != nil {
			log.Printf("load of %s: %v", name, err)
			break
		}
		perThread = load / h.threads
	}
	r.loads[name] = loadSample{perThread: perThread, at: time.Now()}
	return perThread
}

func (r *router) scrapeLoad1(url string) (float64, error) {
	response, err := r.httpClient.Get(url)
	if err != nil {
		return 0, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return 0, fmt.Errorf("status %s", response.Status)
	}
	scanner := bufio.NewScanner(response.Body)
	scanner.Buffer(make([]byte, 1<<20), 1<<20)
	for scanner.Scan() {
		if value, ok := strings.CutPrefix(scanner.Text(), "node_load1 "); ok {
			return strconv.ParseFloat(value, 64)
		}
	}
	if err := scanner.Err(); err != nil {
		return 0, err
	}
	return 0, fmt.Errorf("node_load1 not found")
}

func (r *router) save() error {
	data, err := json.MarshalIndent(r.homes, "", "  ")
	if err != nil {
		return err
	}
	temporary := r.statePath + ".tmp"
	if err := os.WriteFile(temporary, data, 0o644); err != nil {
		return err
	}
	return os.Rename(temporary, r.statePath)
}

func parseHosts(spec string) ([]workerHost, error) {
	var hosts []workerHost
	for _, entry := range strings.Split(spec, ",") {
		name, threads, ok := strings.Cut(entry, "=")
		if !ok || name == "" {
			return nil, fmt.Errorf("%q: want name=threads", entry)
		}
		n, err := strconv.ParseFloat(threads, 64)
		if err != nil || n <= 0 {
			return nil, fmt.Errorf("%q: thread count must be a positive number", entry)
		}
		hosts = append(hosts, workerHost{name: name, threads: n})
	}
	return hosts, nil
}

func main() {
	listen := flag.String("listen", "127.0.0.1:8985", "gRPC listen address")
	casAddress := flag.String("cas", "127.0.0.1:8980", "REv2 CAS address")
	hostSpec := flag.String("hosts", "", "worker hosts that keep affinity state, as name=threads,...")
	exporterPort := flag.Int("exporter-port", 9100, "node_exporter port on each worker host")
	domain := flag.String("domain", "", "DNS suffix of the worker host names")
	statePath := flag.String("state", "", "file that keeps the affinity homes")
	moveAbove := flag.Float64("move-above", 1.5, "load per thread above which a home may move")
	moveBelow := flag.Float64("move-below", 0.5, "load per thread below which a host may take a moved home")
	flag.Parse()

	hosts, err := parseHosts(*hostSpec)
	if err != nil {
		log.Fatalf("-hosts: %v", err)
	}
	if *statePath == "" || !filepath.IsAbs(*statePath) {
		log.Fatalf("-state must be an absolute path")
	}
	if *moveBelow >= *moveAbove {
		log.Fatalf("-move-below must be lower than -move-above")
	}

	conn, err := grpc.NewClient(*casAddress, grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		log.Fatalf("CAS client: %v", err)
	}
	r := &router{
		cas:          remoteexecution.NewContentAddressableStorageClient(conn),
		hosts:        hosts,
		exporterPort: *exporterPort,
		domain:       *domain,
		statePath:    *statePath,
		moveAbove:    *moveAbove,
		moveBelow:    *moveBelow,
		httpClient:   http.Client{Timeout: time.Second},
		homes:        map[string]string{},
		loads:        map[string]loadSample{},
	}
	if data, err := os.ReadFile(*statePath); err == nil {
		if err := json.Unmarshal(data, &r.homes); err != nil {
			log.Fatalf("%s: %v", *statePath, err)
		}
	} else if !os.IsNotExist(err) {
		log.Fatalf("%s: %v", *statePath, err)
	}

	listener, err := net.Listen("tcp", *listen)
	if err != nil {
		log.Fatalf("listen: %v", err)
	}
	server := grpc.NewServer()
	remoteactionrouter.RegisterActionRouterServer(server, r)
	log.Printf("routing on %s for %d worker hosts, %d known homes", *listen, len(hosts), len(r.homes))
	log.Fatal(server.Serve(listener))
}
