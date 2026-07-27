docker login docker-registry.vertech.eu
docker tag tracy/tracy:latest docker-registry.vertech.eu/tracy/tracy:1.0.0
docker pull docker-registry.vertech.eu/tracy/tracy:1.0.2

docker push docker-registry.vertech.eu/tracy/tracy:1.0.1