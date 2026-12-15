# Site B coredns-extra (미등록 대기)

Site B에도 k3s 기본 `coredns`(1 replica)가 존재하므로 동일한 `coredns-extra` 매니페스트를 준비해 두었으나, `clusters/site-b/flux-system/gotk-sync.yaml`에는 등록하지 않았다. Site A 검증이 끝난 뒤 필요 시 별도 PR로 Flux Kustomization을 등록한다.
