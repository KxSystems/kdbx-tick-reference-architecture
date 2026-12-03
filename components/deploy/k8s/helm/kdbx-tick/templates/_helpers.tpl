{{/*
components/deploy/k8s/helm/kdbx-tick/templates/_helpers.tpl

Image refs, labels, storage, probes, TLS — and the three helpers that make the chart follow the
component contract: kdbx-tick.extArgs (the -ext files a role loads, from the enabled components,
mirroring components/<name>/scripts/hooks.sh), kdbx-tick.extAllEnv (the early RA_EXT_ALL list)
and kdbx-tick.schemaDir (SCHEMA_DIR with the dual-mode schemas appended). Dependency checks
fail the render early when a component is enabled without the ones it requires.
*/}}

{{- define "kdbx-tick.image" -}}
{{- printf "%s:%s" .Values.image.repository (.Values.image.tag | toString) -}}
{{- end -}}
{{- define "kdbx-tick.gpuImage" -}}
{{- printf "%s:%s" .Values.cuvs.image.repository (.Values.cuvs.image.tag | toString) -}}
{{- end -}}
{{- define "kdbx-tick.mcpImage" -}}
{{- printf "%s:%s" .Values.mcpImage.repository (.Values.mcpImage.tag | toString) -}}
{{- end -}}
{{- define "kdbx-tick.ingestImage" -}}
{{- printf "%s:%s" .Values.ingest.image.repository (.Values.ingest.image.tag | toString) -}}
{{- end -}}
{{- define "kdbx-tick.enrichImage" -}}
{{- printf "%s:%s" .Values.enrichJob.image.repository (.Values.enrichJob.image.tag | toString) -}}
{{- end -}}

{{/* service FQDN suffix: <namespace>.svc.<clusterDomain> */}}
{{- define "kdbx-tick.svcSuffix" -}}
{{- printf "%s.svc.%s" .Release.Namespace .Values.clusterDomain -}}
{{- end -}}

{{- define "kdbx-tick.labels" -}}
app.kubernetes.io/part-of: kdbx-tick
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end -}}

{{- define "kdbx-tick.securityContext" -}}
runAsUser: {{ .Values.securityContext.runAsUser }}
runAsGroup: {{ .Values.securityContext.runAsGroup }}
fsGroup: {{ .Values.securityContext.fsGroup }}
{{- end -}}

{{/* pull secrets + scheduling — `include ... . | nindent 6` under a pod spec */}}
{{- define "kdbx-tick.podExtras" -}}
{{- with .Values.imagePullSecrets }}
imagePullSecrets:
{{- toYaml . | nindent 2 }}
{{- end }}
{{- with .Values.nodeSelector }}
nodeSelector:
{{- toYaml . | nindent 2 }}
{{- end }}
{{- with .Values.tolerations }}
tolerations:
{{- toYaml . | nindent 2 }}
{{- end }}
{{- with .Values.affinity }}
affinity:
{{- toYaml . | nindent 2 }}
{{- end }}
{{- end -}}

{{- define "kdbx-tick.resources" -}}
{{- with .Values.resources }}
resources:
{{- toYaml . | nindent 2 }}
{{- end }}
{{- end -}}

{{/* volumes: hostPath or shared PVC */}}
{{- define "kdbx-tick.hdbVolume" -}}
- name: hdb-data
{{- if eq .Values.storage.mode "pvc" }}
  persistentVolumeClaim:
    claimName: {{ .Values.storage.hdb.claimName }}
{{- else }}
  hostPath:
    path: {{ .Values.storage.hdb.hostPath }}
    type: DirectoryOrCreate
{{- end }}
{{- end -}}
{{- define "kdbx-tick.tplogsVolume" -}}
- name: tplogs
{{- if eq .Values.storage.mode "pvc" }}
  persistentVolumeClaim:
    claimName: {{ .Values.storage.tplogs.claimName }}
{{- else }}
  hostPath:
    path: {{ .Values.storage.tplogs.hostPath }}
    type: DirectoryOrCreate
{{- end }}
{{- end -}}
{{- define "kdbx-tick.idbVolume" -}}
- name: idb-data
{{- if eq .Values.storage.mode "pvc" }}
  persistentVolumeClaim:
    claimName: {{ .Values.intradayWritedown.storage.claimName }}
{{- else }}
  hostPath:
    path: {{ .Values.intradayWritedown.storage.hostPath }}
    type: DirectoryOrCreate
{{- end }}
{{- end -}}

{{/*
Role -> listening port: the single source of truth for probes, scrape annotations, monitors and
the commands. Ports are fixed per role in k8s (every pod has its own IP, so the bare-metal
PARALLEL_PORT_RANGE_START + 3i arithmetic is gone); they follow samples/env/core.env and the
components' fragments where those are fixed.
*/}}
{{- define "kdbx-tick.rolePorts" -}}
tp: 5010
rdb: 5011
hdb: 5012
gw: 5013
fh: 5014
idb: 5015
rte: 5016
wdb: 5017
qr: 5018
rest-gw: 5019
ingest: 5020
rdb-replica: 5040
hdb-replica: 5041
qp: 5042
mcp: 8000
{{- end -}}
{{- define "kdbx-tick.port" -}}
{{- $ports := include "kdbx-tick.rolePorts" . | fromYaml -}}
{{- index $ports .role -}}
{{- end -}}

{{- define "kdbx-tick.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{- .Values.serviceAccount.name | default (printf "%s-app" .Release.Name) -}}
{{- else -}}
{{- .Values.serviceAccount.name | default "default" -}}
{{- end -}}
{{- end -}}

{{/*
Component contract. Fail early when a component is enabled without its dependencies
(the same tree the launcher resolves: dual-mode -> query-api + batch-ingest; gpu, doc-ingest ->
dual-mode; mcp -> query-api).
*/}}
{{- define "kdbx-tick.checkDeps" -}}
{{- $c := .Values.components -}}
{{- if and $c.dualMode.enabled (not (and $c.queryApi.enabled $c.batchIngest.enabled)) -}}
{{- fail "components.dualMode requires components.queryApi and components.batchIngest" -}}
{{- end -}}
{{- if and $c.gpu.enabled (not $c.dualMode.enabled) -}}{{- fail "components.gpu requires components.dualMode" -}}{{- end -}}
{{- if and $c.docIngest.enabled (not $c.dualMode.enabled) -}}{{- fail "components.docIngest requires components.dualMode" -}}{{- end -}}
{{- if and $c.mcp.enabled (not $c.queryApi.enabled) -}}{{- fail "components.mcp requires components.queryApi" -}}{{- end -}}
{{- end -}}

{{/* The attached-component list (for labels and NOTES), in launcher order */}}
{{- define "kdbx-tick.stack" -}}
{{- $c := .Values.components -}}
{{- $l := list -}}
{{- if $c.intradayWritedown.enabled }}{{ $l = append $l "intraday-writedown" }}{{ end -}}
{{- if $c.queryScaling.enabled }}{{ $l = append $l "query-scaling" }}{{ end -}}
{{- if $c.queryApi.enabled }}{{ $l = append $l "query-api" }}{{ end -}}
{{- if $c.batchIngest.enabled }}{{ $l = append $l "batch-ingest" }}{{ end -}}
{{- if $c.dualMode.enabled }}{{ $l = append $l "dual-mode" }}{{ end -}}
{{- if $c.gpu.enabled }}{{ $l = append $l "gpu" }}{{ end -}}
{{- if $c.docIngest.enabled }}{{ $l = append $l "doc-ingest" }}{{ end -}}
{{- if $c.mcp.enabled }}{{ $l = append $l "mcp" }}{{ end -}}
{{- join "," $l -}}
{{- end -}}

{{/* SCHEMA_DIR: the deployment's schemas, plus dual-mode's role tables when that component is on */}}
{{- define "kdbx-tick.schemaDir" -}}
{{- if .Values.components.dualMode.enabled -}}
{{- printf "%s:/opt/ra/components/dual-mode/schemas" .Values.qConfig.schemaDir -}}
{{- else -}}
{{- .Values.qConfig.schemaDir -}}
{{- end -}}
{{- end -}}

{{/*
Extension files per role, mirroring the components' hooks.sh (RA_EXT_<PROC>); emitted as a
command-line fragment " -ext f1 f2" (empty when none) so it works for any -procName.
Call with (dict "root" . "role" "hdb").
*/}}
{{- define "kdbx-tick.extArgs" -}}
{{- $c := .root.Values.components -}}
{{- $f := list -}}
{{- if eq .role "tp" -}}
  {{- if $c.intradayWritedown.enabled }}{{ $f = append $f "components/intraday-writedown/src/tp-ext.q" }}{{ end -}}
  {{- if $c.queryScaling.enabled }}{{ $f = append $f "components/query-scaling/src/tp-ext.q" }}{{ end -}}
{{- else if eq .role "rdb" -}}
  {{- if $c.intradayWritedown.enabled }}{{ $f = append $f "components/intraday-writedown/src/rdb-query.q" }}{{ end -}}
{{- else if eq .role "rdb-replica" -}}
  {{- if $c.intradayWritedown.enabled }}{{ $f = append $f "components/intraday-writedown/src/rdb-query.q" }}{{ end -}}
{{- else if or (eq .role "hdb") (eq .role "hdb-replica") -}}
  {{- if $c.dualMode.enabled }}{{ $f = append $f "components/dual-mode/src/hdb-ext.q" }}{{ end -}}
  {{- if $c.gpu.enabled }}{{ $f = append $f "components/gpu/src/hdb-gpu-ext.q" }}{{ end -}}
{{- else if eq .role "gw" -}}
  {{- if $c.queryScaling.enabled }}{{ $f = append $f "components/query-scaling/src/gw-ext.q" }}{{ end -}}
  {{- if $c.intradayWritedown.enabled }}{{ $f = append $f "components/intraday-writedown/src/gw-ext.q" }}{{ end -}}
  {{- if $c.queryApi.enabled }}{{ $f = append $f "components/query-api/src/gw-ext.q" }}{{ end -}}
  {{- if $c.dualMode.enabled }}{{ $f = append $f "components/dual-mode/src/gw-ext.q" }}{{ end -}}
  {{- if $c.gpu.enabled }}{{ $f = append $f "components/gpu/src/api-ext.q" }}{{ end -}}
{{- else if eq .role "qr" -}}
  {{- if $c.dualMode.enabled }}{{ $f = append $f "components/dual-mode/src/qr-ext.q" }}{{ end -}}
  {{- if $c.gpu.enabled }}{{ $f = append $f "components/gpu/src/qr-ext.q" }}{{ end -}}
{{- else if eq .role "qp" -}}
  {{- if $c.dualMode.enabled }}{{ $f = append $f "components/dual-mode/src/qp-ext.q" }}{{ end -}}
  {{- if $c.gpu.enabled }}{{ $f = append $f "components/gpu/src/qp-ext.q" }}{{ end -}}
{{- end -}}
{{- if $f }} -ext {{ join " " $f }}{{ end -}}
{{- end -}}

{{/* RA_EXT_ALL: early extensions every process loads right after the catalog */}}
{{- define "kdbx-tick.extAllEnv" -}}
{{- $c := .Values.components -}}
{{- $f := list -}}
{{- if $c.intradayWritedown.enabled }}{{ $f = append $f "components/intraday-writedown/src/catalog-ext.q" }}{{ end -}}
{{- if $c.dualMode.enabled }}{{ $f = append $f "components/dual-mode/src/catalog-ext.q" }}{{ end -}}
{{- if $c.docIngest.enabled }}{{ $f = append $f "components/doc-ingest/src/catalog-ext.q" }}{{ end -}}
- { name: RA_HOME, value: /opt/ra }
- { name: RA_EXT_ALL, value: {{ join " " $f | quote }} }
{{- end -}}

{{/* Environment every q container needs: catalog, schemas, logging/metrics, TLS */}}
{{- define "kdbx-tick.baseEnv" -}}
- { name: CATALOG_FILE, value: {{ .Values.qConfig.catalogFile | quote }} }
- { name: SCHEMA_DIR, value: {{ include "kdbx-tick.schemaDir" . | quote }} }
- { name: RTE_ENRICH_FILE, value: {{ .Values.qConfig.rteEnrichFile | quote }} }
- { name: HDB_DIR, value: /opt/ra/app/hdb }
- { name: TPLOG_DIR, value: /opt/ra/app/tplogs }
- { name: IDB_DIR, value: /opt/ra/app/idb }
- { name: PROCESS_LOG_DIR, value: /opt/ra/app/proclogs }
{{ include "kdbx-tick.extAllEnv" . }}
{{ include "kdbx-tick.metricsEnv" . }}
{{ include "kdbx-tick.tlsEnv" . }}
{{- end -}}

{{/* Embedding geometry for the dual-mode HDBs, the ingest listener and the enrichment job */}}
{{- define "kdbx-tick.embedEnv" -}}
- { name: AIU_LIB,      value: /opt/ra/components/dual-mode/utils/ai_utilities.q }
- { name: EMBED_MODEL,  value: {{ .Values.embed.model | quote }} }
- { name: EMBED_DIMS,   value: {{ .Values.embed.dims | quote }} }
- { name: EMBED_METRIC, value: {{ .Values.embed.metric | quote }} }
- { name: EMBED_PASSAGE_PREFIX, value: {{ .Values.embed.passagePrefix | quote }} }
- { name: EMBED_QUERY_PREFIX,   value: {{ .Values.embed.queryPrefix | quote }} }
- { name: EMBED_HNSW_M,        value: {{ .Values.hnsw.m | quote }} }
- { name: EMBED_HNSW_EFC,      value: {{ .Values.hnsw.efConstruction | quote }} }
- { name: EMBED_HNSW_EFSEARCH, value: {{ .Values.hnsw.efSearch | quote }} }
- { name: HF_HUB_OFFLINE,       value: "1" }
- { name: TRANSFORMERS_OFFLINE, value: "1" }
{{- end -}}

{{/* cuVS settings for a designated GPU HDB (the gpu component's component.env) */}}
{{- define "kdbx-tick.cuvsEnv" -}}
- { name: CUVS_ENABLE,           value: "1" }
- { name: CAGRA_INDEX_HOME,      value: {{ .Values.cuvs.indexHome | quote }} }
- { name: CUVS_HDB_COUNT,        value: {{ .Values.cuvs.hdbCount | quote }} }
- { name: CUVS_GPU_ID,           value: {{ .Values.cuvs.gpuId | quote }} }
- { name: CUVS_INDEX_NAME,       value: {{ .Values.cuvs.indexName | quote }} }
- { name: CUVS_BUILD_ALGO,       value: {{ .Values.cuvs.buildAlgo | quote }} }
- { name: CUVS_INS_BATCH,        value: {{ .Values.cuvs.insBatch | quote }} }
- { name: CUVS_GRAPH_DEGREE,     value: {{ .Values.cuvs.graphDegree | quote }} }
- { name: CUVS_INT_GRAPH_DEGREE, value: {{ .Values.cuvs.intGraphDegree | quote }} }
- { name: CUVS_NN_DESCENT_NITER, value: {{ .Values.cuvs.nnDescentNiter | quote }} }
- { name: CUVS_LIB_PATH,         value: {{ .Values.cuvs.libPath | quote }} }
- { name: OMP_NUM_THREADS,       value: {{ .Values.cuvs.ompThreads | quote }} }
- { name: OMP_PLACES,            value: {{ .Values.cuvs.ompPlaces | quote }} }
- { name: OMP_PROC_BIND,         value: {{ .Values.cuvs.ompProcBind | quote }} }
{{- end -}}

{{/*
Metrics + logging env for a q container. core/utils/metrics.q serves /metrics, /health and
/ready on the process's OWN port via .z.ph — no sidecar, no second listener. LOG_STDOUT keeps
the console sinks for a log collector; LOG_FILE=0 drops the file.
*/}}
{{- define "kdbx-tick.metricsEnv" -}}
- { name: METRICS_ENABLED, value: {{ ternary "1" "0" .Values.observability.metrics.enabled | quote }} }
{{- if .Values.observability.metrics.enabled }}
- { name: METRICS_PREFIX,  value: {{ .Values.observability.metrics.prefix | quote }} }
{{- end }}
- { name: LOG_STDOUT, value: {{ ternary "1" "0" .Values.observability.logging.stdout | quote }} }
- { name: LOG_FILE,   value: {{ ternary "1" "0" .Values.observability.logging.file | quote }} }
{{- end -}}

{{/* Prometheus scrape annotations; call with (dict "root" . "role" "hdb-replica") */}}
{{- define "kdbx-tick.scrapeAnnotations" -}}
{{- $root := .root -}}
{{- if and $root.Values.observability.metrics.enabled $root.Values.observability.metrics.annotations -}}
prometheus.io/scrape: "true"
prometheus.io/port: {{ include "kdbx-tick.port" (dict "role" .role) | quote }}
prometheus.io/path: /metrics
{{- end -}}
{{- end -}}

{{/*
Liveness / readiness / startup probes for a q container; (dict "root" . "role" "hdb"), nindent 10.
q is single-threaded on its main loop: a process building an index or replaying a tplog is busy,
not dead, so liveness tolerates a stall at least as long as the -T timeout and startupProbe gives
a cold vector HDB its build time (observability.probes.overrides). Readiness is deliberately
shallow (/ready): gating the QR on "search routable" would deadlock the stack, because the QPs
that make a worker capable reach the QR through its Service.
*/}}
{{- define "kdbx-tick.probes" -}}
{{- $root := .root -}}
{{- $role := .role -}}
{{- $p := $root.Values.observability.probes -}}
{{- if $p.enabled -}}
{{- $port := include "kdbx-tick.port" (dict "role" $role) -}}
{{- $ov := (index $p.overrides $role) | default dict -}}
{{- $live := merge (deepCopy ($ov.liveness | default dict)) $p.liveness -}}
{{- $start := merge (deepCopy ($ov.startup | default dict)) $p.startup -}}
{{- $ready := merge (deepCopy ($ov.readiness | default dict)) $p.readiness -}}
{{- if $root.Values.observability.metrics.enabled }}
startupProbe:
  httpGet: { path: /health, port: {{ $port }} }
  periodSeconds: {{ $start.periodSeconds }}
  timeoutSeconds: {{ $start.timeoutSeconds }}
  failureThreshold: {{ $start.failureThreshold }}
livenessProbe:
  httpGet: { path: /health, port: {{ $port }} }
  periodSeconds: {{ $live.periodSeconds }}
  timeoutSeconds: {{ $live.timeoutSeconds }}
  failureThreshold: {{ $live.failureThreshold }}
{{- if $ready.enabled }}
readinessProbe:
  httpGet: { path: /ready, port: {{ $port }} }
  periodSeconds: {{ $ready.periodSeconds }}
  timeoutSeconds: {{ $ready.timeoutSeconds }}
  failureThreshold: {{ $ready.failureThreshold }}
{{- end }}
{{- else }}
startupProbe:
  tcpSocket: { port: {{ $port }} }
  periodSeconds: {{ $start.periodSeconds }}
  failureThreshold: {{ $start.failureThreshold }}
livenessProbe:
  tcpSocket: { port: {{ $port }} }
  periodSeconds: {{ $live.periodSeconds }}
  failureThreshold: {{ $live.failureThreshold }}
{{- end }}
{{- end -}}
{{- end -}}

{{- define "kdbx-tick.topologySpread" -}}
{{- $root := .root -}}
{{- if $root.Values.topologySpread.enabled }}
topologySpreadConstraints:
  - maxSkew: {{ $root.Values.topologySpread.maxSkew }}
    topologyKey: {{ $root.Values.topologySpread.topologyKey }}
    whenUnsatisfiable: {{ $root.Values.topologySpread.whenUnsatisfiable }}
    labelSelector:
      matchLabels: { app: {{ .role }} }
{{- end }}
{{- end -}}

{{/*
In-mesh q-IPC TLS, off by default (edge TLS terminates at the ALB/proxy). core/utils/tls.q keeps
the caller's real peer hostname when TLS_HOST is unset, so one certificate whose SANs cover the
service and per-pod names (templates/tls.yaml) is enough.
*/}}
{{- define "kdbx-tick.tlsEnv" -}}
{{- if .Values.tls.mesh.enabled }}
- { name: TLS_MODE, value: {{ .Values.tls.mesh.mode | quote }} }
- { name: TLS_HOST, value: {{ .Values.tls.mesh.host | quote }} }
- { name: SSL_CERT_FILE,    value: {{ printf "%s/tls.crt" .Values.tls.mesh.mountPath | quote }} }
- { name: SSL_KEY_FILE,     value: {{ printf "%s/tls.key" .Values.tls.mesh.mountPath | quote }} }
- { name: SSL_CA_CERT_FILE, value: {{ printf "%s/ca.crt" .Values.tls.mesh.mountPath | quote }} }
{{- else }}
- { name: TLS_MODE, value: "0" }
{{- end }}
{{- end -}}
{{- define "kdbx-tick.tlsVolumeMount" -}}
{{- if .Values.tls.mesh.enabled }}
- { name: mesh-tls, mountPath: {{ .Values.tls.mesh.mountPath | quote }}, readOnly: true }
{{- end }}
{{- end -}}
{{- define "kdbx-tick.tlsVolume" -}}
{{- if .Values.tls.mesh.enabled }}
- { name: mesh-tls, secret: { secretName: {{ .Values.tls.mesh.secretName | quote }} } }
{{- end }}
{{- end -}}

{{/* chown initContainer for hostPath dirs (kubelet creates them root:root 0755); not needed for PVCs */}}
{{- define "kdbx-tick.chownInit" -}}
{{- $root := .root -}}
{{- if eq $root.Values.storage.mode "hostPath" }}
initContainers:
  - name: chown-dirs
    image: {{ include "kdbx-tick.image" $root }}
    imagePullPolicy: {{ $root.Values.image.pullPolicy }}
    securityContext: { runAsUser: 0 }
    command: ["sh","-c","chown {{ $root.Values.securityContext.runAsUser }}:{{ $root.Values.securityContext.runAsGroup }} {{ .dirs }}"]
    volumeMounts:
{{- if contains "/opt/ra/app/tplogs" .dirs }}
      - { name: tplogs, mountPath: /opt/ra/app/tplogs }
{{- end }}
{{- if contains "/opt/ra/app/hdb" .dirs }}
      - { name: hdb-data, mountPath: /opt/ra/app/hdb }
{{- end }}
{{- if contains "/opt/ra/app/idb" .dirs }}
      - { name: idb-data, mountPath: /opt/ra/app/idb }
{{- end }}
{{- end }}
{{- end -}}

{{/*
HDB refresh targets for the loaders (reload-ports.sh): the core HDB, then every worker HDB with
query-scaling. The index writer goes first: the core HDB without query-scaling, HDB_0 with it.
*/}}
{{- define "kdbx-tick.reloadTargets" -}}
{{- $suffix := include "kdbx-tick.svcSuffix" . -}}
{{- $t := list (printf "hdb-0.hdb.%s:5012" $suffix) -}}
{{- if .Values.components.queryScaling.enabled -}}
{{- range $i := until (int .Values.tripletCount) }}{{ $t = append $t (printf "hdb-replica-%d.hdb-replica.%s:5041" $i $suffix) }}{{ end -}}
{{- end -}}
{{- join " " $t -}}
{{- end -}}
{{- define "kdbx-tick.reloadWriter" -}}
{{- $suffix := include "kdbx-tick.svcSuffix" . -}}
{{- if .Values.components.queryScaling.enabled -}}
{{- printf "hdb-replica-0.hdb-replica.%s:5041" $suffix -}}
{{- else -}}
{{- printf "hdb-0.hdb.%s:5012" $suffix -}}
{{- end -}}
{{- end -}}
