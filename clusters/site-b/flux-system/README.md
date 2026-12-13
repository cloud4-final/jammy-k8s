이 사이트의 Flux 컨트롤러와 동기화 리소스는 이 디렉터리의 kubectl Kustomize 빌드로 적용한다.

사이트 age 개인 키를 담은 Secret을 다음 형식으로 준비한다.

`kubectl -n flux-system create secret generic sops-age --from-file=age.agekey=<경로>`
