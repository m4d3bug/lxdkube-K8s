# GitLab

`values.yaml` is the complete human-maintained override set for GitLab chart 9.11.17. The chart
is deployed by the multi-source Argo CD Application in `applications/gitlab.yaml`.
S3 credentials are restored/generated outside Git by `bootstrap.sh`; they are never committed.
