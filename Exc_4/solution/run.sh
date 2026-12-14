#!/bin/sh
# Builds the orderservice image and starts the database and the orderservice as containers.
# Both containers use the host network, so the orderservice reaches the database at 127.0.0.1.

# remove old containers from an earlier run (the data stays in the volume)
docker rm -f orderservice orderdb 2>/dev/null

# build the orderservice image with the multi-stage Dockerfile
docker build -t orderservice .

# volume for the database files, so the data survives when the container is removed
docker volume create orderdb-data

# start the PostgreSQL database
docker run -d --name orderdb --network host --env-file debug.env -v orderdb-data:/var/lib/postgresql/18/docker postgres:18

# wait until the database accepts connections
until docker exec orderdb pg_isready -h 127.0.0.1 -p 5555 -U docker -d order; do sleep 1; done

# start the orderservice
docker run -d --name orderservice --network host --env-file debug.env orderservice