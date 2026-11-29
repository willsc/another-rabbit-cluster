"""Model a private TCP load balancer in the isolated integration network."""
import select
import socket
import threading


def relay(client, target):
    with client, socket.create_connection(target, 5) as remote:
        while True:
            for source in select.select([client, remote], [], [], 30)[0]:
                data = source.recv(65536)
                if not data:
                    return
                (remote if source is client else client).sendall(data)


def listen(port, target):
    with socket.create_server(('0.0.0.0', port)) as sock:
        while True:
            threading.Thread(target=relay, args=(sock.accept()[0], target), daemon=True).start()
