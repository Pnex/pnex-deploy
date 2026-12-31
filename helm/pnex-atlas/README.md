# pnex-atlas

![Version: 0.6.0](https://img.shields.io/badge/Version-0.6.0-informational?style=flat-square) ![Type: application](https://img.shields.io/badge/Type-application-informational?style=flat-square) ![AppVersion: 0.6.0](https://img.shields.io/badge/AppVersion-0.6.0-informational?style=flat-square)

PNeX Atlas on Kubernetes — geocoder, routing, background map and public transport from files on S3. Each one is optional.

## Installation

```bash
helm repo add pnex https://pnex.github.io/pnex-deploy
helm repo update
helm install pnex-atlas pnex/pnex-atlas --set artifact=s3://my-bucket/channels/prod.json
```

`artifact` starts the geocoder, `routingArtifact` the routing, `basemapArtifact` the background map and `transitArtifact`
the public transport. Give one or more.
For the map alone, from a PMTiles file of the planet and a small file with the styles, the fonts and the icons:

```bash
helm install map pnex/pnex-atlas \
  --set basemapArtifact="s3://maps/planet.pmtiles s3://my-bucket/artifacts/basemap.tar"
```

Each pod opens its port immediately, then copies the files of the geocoder, of the routing and of the public transport to its cache volume. The
map stays on S3: the pod reads only the parts that it needs. The first load of a large region takes minutes, and
`/health/ready` gives 503 during this time. During an upgrade, the old pods serve until the new pods are ready.

A bucket with a key needs a Secret:

```bash
kubectl create secret generic geo-s3 \
  --from-literal=AWS_ACCESS_KEY_ID=... --from-literal=AWS_SECRET_ACCESS_KEY=...
helm upgrade --install pnex-atlas pnex/pnex-atlas \
  --set artifact=s3://my-bucket/channels/prod.json --set s3.existingSecret=geo-s3
```

**Homepage:** <https://pnex.io>

## Source Code

* <https://github.com/Pnex/pnex-atlas>

## Requirements

Kubernetes: `>=1.27.0-0`

## Values

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| artifact | string | `""` | Geocoder: Artifact or Channel, `s3://bucket/artifacts/geo-2026-W53-be.tar` or `s3://bucket/channels/prod.json`. The name of a region also works: `fr`, or `fr be lu`. |
| artifactPoll | int | `300` | Seconds between two reads of a Channel (`0` = never). |
| basemapArtifact | string | `""` | Basemap: Artifact, Channel or raw PMTiles file. Several URLs with a space between them: `s3://maps/planet.pmtiles s3://maps/relief.pmtiles s3://bucket/basemap.tar`. The relief gives the 3D map. |
| cache.inMemory | bool | `false` | `true` = no disk: the volume is in the memory of the pod. Set `limit` too, and a memory limit above `size`. |
| cache.limit | string | `""` | Largest size of the search files on the volume, for example `40Gi`: the pod removes the parts that no query uses. Empty = all the files, the fastest searches. The volume also needs space for the files with no limit (12Gi for the world, 3Gi for France) and for the routing. |
| cache.persistent | bool | `false` | `true` = the volume stays when the pod changes: an upgrade copies only the new data, not all the files again. The pods are then in a StatefulSet, one replaced after the other, and with one replica an upgrade stops the service for the time of a start. Empty `storageClass` = the default StorageClass. Helm does not delete the volumes. |
| cache.size | string | `"20Gi"` | Size of the cache volume of each pod. A Channel change needs space for two Artifacts. |
| cache.storageClass | string | `""` | Empty = `emptyDir` on the disk of the node. Otherwise each pod gets a volume of this StorageClass, deleted with the pod. |
| channels | string | `""` | Folder of the Channels in your bucket, for the names of the regions: `s3://bucket/atlas/channels`. Empty = the public files on GitHub. |
| clientHeader | string | `""` | Header where the proxy writes the address of the client, for the limit per client. Set it only behind a proxy that writes it: otherwise a client chooses its address. Empty behind a proxy = all the clients share one limit. |
| credentialsSecret | string | `""` | Secret you manage, key `credentials.json`: the headers of each private https source and the keys of each other bucket. Empty = none. |
| extraEnv | list | `[]` |  |
| image.digest | string | `""` |  |
| image.pullPolicy | string | `"IfNotPresent"` |  |
| image.repository | string | `"docker.io/shanisma/pnex-atlas"` |  |
| image.tag | string | `""` | Defaults to .Chart.AppVersion. `digest` wins over `tag`. |
| imagePullSecrets | list | `[]` |  |
| ingress.annotations | object | `{}` |  |
| ingress.className | string | `"nginx"` |  |
| ingress.enabled | bool | `false` |  |
| ingress.host | string | `""` |  |
| ingress.tlsSecret | string | `""` | `kubernetes.io/tls` Secret. Empty = TLS is terminated in front of the cluster. |
| nodeSelector | object | `{}` |  |
| replicas | int | `1` |  |
| resources | object | `{"limits":{"memory":"2Gi"},"requests":{"cpu":"500m","memory":"2Gi"}}` | The server maps its files in memory: the page cache needs room over the request. With `cache.limit`, the server keeps its memory below the limit of the pod. 2Gi is the efficient minimum for the world: with 1Gi the server operates, but many searches read the disk again and are slower. |
| routingArtifact | string | `""` | Router: Artifact or Channel, `s3://bucket/artifacts/valhalla-2026-W53-be.tar`. Several URLs = one Zone each, with a space between them. |
| s3.allowHttp | bool | `false` | Plain http endpoint (local tests only). |
| s3.endpoint | string | `""` | S3-compatible endpoint. Empty = AWS. |
| s3.existingSecret | string | `""` | Secret you manage, keys `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`. Empty = anonymous read of a public bucket. |
| s3.region | string | `"us-east-1"` |  |
| serverUrl | string | `""` | URL of the server for the browsers, in the styles of the Basemap: `https://map.example.com`. Empty = from the headers of the request. |
| startupSeconds | int | `1800` | Seconds that the first load of the Artifact can take. |
| tolerations | list | `[]` |  |
| transitArtifact | string | `""` | Public transport: Artifact or Channel, `s3://bucket/artifacts/transit-2026-W53-lu.tar`. The name of a region also works: `lu`, or `fr lu`. |

<!-- Generated by helm-docs from values.yaml and README.md.gotmpl: edit those, then run `helm-docs --chart-search-root helm`. -->
