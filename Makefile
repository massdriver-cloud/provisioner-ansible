# Makefile for building Docker image

# Variables
IMAGE_NAME := massdrivercloud/provisioner-ansible
TAG := test

# Default target
all: build

# Build Docker image
build:
	docker build -t $(IMAGE_NAME):$(TAG) .

# Push Docker image to registry
push:
	docker push $(IMAGE_NAME):$(TAG)

# Clean up Docker images
clean:
	docker rmi $(IMAGE_NAME):$(TAG)

.PHONY: all build push clean

# Run the image against the example bundle in test/ (xo is stubbed)
test: build
	./test/run.sh $(IMAGE_NAME):$(TAG)

.PHONY: test
