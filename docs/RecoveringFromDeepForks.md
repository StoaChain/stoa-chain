# Recovering from deep forks

Help! My node stopped at startup with a fatal error like this one:

```
RewindLimitExceeded ...
{"details":{"limit":480,"last":"...","target":"..."},"message":"Your node is
part of a losing fork longer than your reorg-limit, which is a situation that
requires manual intervention. For information on recovering from this, please
consult: https://github.com/StoaChain/stoa-chain/blob/main/docs/RecoveringFromDeepForks.md"}
```

`last` is the block the node's Pact state was at, and `target` is the block it
was asked to rewind to.

This means that the node's latest Pact state is on a fork whose common ancestor
with the chain it now follows is more than `reorg-limit` blocks behind
(`--reorg-limit`, default 480):

```
                     (htA, hashA)
   ... history ... - o - o - o - ... - o
                     |                 (htOld, hashOld)
                     |
                     ` - o - o - ... - o
                                       (htNew, hashNew)
```

The node refuses to rewind further than `reorg-limit` on its own, because a
fork that deep is very unlikely without a software problem or an attack, and
both need an operator to look at them.

## Recovery method A: get the database from a node you trust

If you run another node, or another operator of the network gives you a copy,
an up-to-date database is the fastest way to catch up. Copy the whole database
directory (`--database-directory`) while both nodes are stopped:

```
remote-node# systemctl stop stoa-node
remote-node# tar czf stoa-db.tar.gz -C /var/lib/stoa db
remote-node# systemctl start stoa-node

our-node# systemctl stop stoa-node
our-node# rm -rf /var/lib/stoa/db
our-node# ssh root@remote-node 'cat stoa-db.tar.gz' | tar xzf - -C /var/lib/stoa
our-node# systemctl start stoa-node
```

(`stoa-node` and `/var/lib/stoa/db` are the service and the database directory
that `deploy.sh` sets up; use your own if you run the node differently, for
example in a container.)

## Recovery method B: restart the node below the fork

This is slower, but needs nobody else. The error names the block the node was
asked to rewind to; restart the node with an initial block height limit below
that block, so that it starts from a cut that is not on the losing fork:

```
initial_block_height_limit = height_target - 50
```

Either pass `--initial-block-height-limit <value>`, or set it in the
configuration file:

```
chainweb:
  cuts:
    initialBlockHeightLimit: <value>
```

Watch the logs. Once the node has joined the right fork, remove the setting
again; the node does not need another restart for that.

### Catching up only from nodes you trust

To make sure the node catches up only from known nodes, set `p2p.private`
(`--enable-private`) and list those nodes as its known peers
(`--known-peer-info`):

```
chainweb:
  p2p:
    private: true
```

This refuses nodes that are not in the node's peer list, so that it can catch
up faster from the ones you chose.
