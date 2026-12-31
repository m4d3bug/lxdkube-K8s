# External GitLab data services

GitLab chart 10 requires external PostgreSQL and Redis. This Application creates new
PostgreSQL 17 and Redis 7.2 instances with new local-path PVCs and existing credentials.
The chart 9 instances remain available for rollback until the database copy is verified.
