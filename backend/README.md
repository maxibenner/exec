# Exec backend

Headless agent runner and manager.

## Run via Docker

Build from this folder.

```sh
docker build -t exec-agent ./backend
docker run -d --name exec-agent \
  --mount source=exec-profile,target=/var/lib/exec/profile \
  --mount source=exec-workspaces,target=/workspaces \
  exec-agent
```

## Setup

To connect an OpenAI account, run the following command and follow the displayed instructions.

```sh
docker exec -it exec-agent exec-agent-admin providers connect openai --device-code
```

## Connect to the backend

Exec Remote connects through a WebSocket relay, not directly to the backend’s port. If you don’t already have a relay, you can set one up [like this](../relay/README.md).
Once you have a wss:// relay URL reachable by both the container and your remote device, run:

```sh
docker exec exec-agent exec-agent-admin remote configure --relay wss://relay.example.com
```

Then check the status with:

```sh
docker exec exec-agent exec-agent-admin remote status
```

Generate a pairing code with the following command and paste it into the remote app.

```sh
docker exec -it exec-agent exec-agent-admin remote invite
```
