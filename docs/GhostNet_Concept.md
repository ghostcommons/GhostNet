# GhostNet — Concept Document (v0.2, carried into repo)

> An ephemeral, decentralized social platform formed by physical crowds.
> Walk into a crowd. Open GhostNet. The people physically around you are the network.

GhostNet is an open-source, infrastructureless social-media platform in which temporary communities form from physical co-presence. Instead of joining a centrally hosted community, users' devices discover one another and collectively provide the social graph, content storage, media distribution, synchronization, and local feed for the place or crowd they currently occupy.

The project builds deliberately on existing peer-to-peer, local-first, delay-tolerant, mesh, content-addressed, and opportunistic-networking research rather than claiming to invent it. The goal is to combine these into a polished consumer application that feels like a real social platform while remaining useful without a conventional social-media backend.

## 1. Product thesis

A social network that materializes wherever people gather, changes as they move, and can disappear when they leave.

- No mandatory central account for the basic experience.
- No central feed server is required for a local Ghost to function.
- A Ghost can form automatically from nearby participating devices.
- Physical movement can split, merge, bridge, and reshape communities.
- Posts and media are stored and replicated across participating devices.
- Feeds can be ranked locally on the user's device.
- Content may expire or disappear when nobody carries it anymore.
- Persistent identity and relationships are optional rather than assumed.
- The application should remain meaningfully useful with cellular data and internet access disabled.

## 2. What is a Ghost?

A Ghost is a temporary social environment inferred or created from a population of mutually reachable or opportunistically connected devices — a concert crowd, conference, university area, stadium, apartment complex, train, campground, protest, neighborhood gathering, cruise, emergency zone, etc.

Basic flow: open GhostNet → device discovers participating peers → runtime determines the current local Ghost(s) → user immediately sees locally available posts, media, needs, announcements, conversations. A managed event may optionally publish a signed Ghost identity, but organizer infrastructure should not be required for the peer network itself to function.

## 3. Defining behavior: physical topology is social topology

When crowds split, Ghosts can split. When crowds meet, Ghosts can merge. When people move, they can carry information between temporary communities. A festival may start as one large Ghost; as attendees move between stages, stable local clusters can develop different feeds/content availability; when crowds mix, state reconciles per content scope and replication rules.

## 4. GhostNet should feel like a real social platform

Not merely an offline messenger — should eventually support the familiar richness of modern social media, with a different architecture underneath.

## 5. Images and media distribution

Media should be content-addressed and distributed progressively — no assumption of a conventional CDN.

**Images**: metadata + small thumbnail propagate first; devices fetch full image only when needed; multiple peers cache verified copies; original publisher doesn't need to stay present once several devices have it.

**Video**: substantially more demanding. Create a GhostNet-friendly derivative rather than flood the crowd with a high-bitrate original. Transcode locally, divide into content-addressed chunks, fetch from one or several peers. Metadata/poster frame propagate before full media; content hashes verify untrusted chunks; popular media naturally acquires more cached copies; unpopular media need not consume the whole network's storage/bandwidth; original high-res media stays on the creator's device unless explicitly shared.

## 6. Virality becomes physical replication

Popularity creates infrastructure: the crowd is simultaneously the audience, storage layer, and local CDN. A concert clip might begin with one copy, spread to ten nearby devices, then hundreds as people request it and move through the venue.

## 7. Decay and disappearance

Content can carry expiration and replication policies: TTL, max replication/cache budget, Ghost-local scope, optional carry-across-Ghosts policy, user pinning/deliberate preservation, popularity/confirmation-informed caching. If a post is ignored, its creator leaves, TTL expires, and no peer retains it, content can genuinely disappear. Permanence is earned or deliberately chosen, not silently provided by an indefinite central database.

## 7.5 Product philosophy: finite social media

GhostNet's ephemerality is a deliberate product philosophy, not just a storage characteristic. Most platforms are built around effectively infinite content. GhostNet can instead be finite by design: a user should be able to reach the end of a Ghost ("You're caught up with this Ghost") with no global recommendation feed importing unrelated content to keep the user scrolling. New content should primarily appear because something in the user's physical environment changed.

The physical world becomes the discovery mechanism: move through the world, encounter people and places, and the digital social environment changes with them.

Design principles:
- The feed must be allowed to end; infinite scroll is not a requirement.
- A global Explore feed should not silently undermine the physical/local nature of GhostNet.
- Old Ghosts should not automatically become permanent archives just to manufacture more content.
- Global follower counts, engagement scores, streaks, permanent public status metrics — treat cautiously.
- Persistent relationships should remain deliberate, not automatic.
- Local ranking should help users understand the current Ghost, not maximize time in-app.
- Disappearance is a feature.

GhostNet can be a social-media platform that sometimes gives the user a reason to stop using it. This philosophy should be protected as the product evolves.

## 7.6 Here and Echoes: how content crosses Ghost boundaries

Storage, propagation, and visibility are three separate concerns, not one. A device may keep an object cached, be willing to relay it to the next peer it meets, and still not show that object in its current Ghost's feed — all three states are independent and all three are meaningful. This is what makes it possible for content to physically travel between Ghosts without recreating a global feed: carrying an object is not the same as surfacing it.

TTL is the load-bearing invariant that makes this safe. Every expiring object carries an immutable `created_at`/`expires_at` pair set once at creation; replication, popularity, reactions, comments, and movement between Ghosts must never reset or extend it. Attention may make an object travel farther through the crowd, but attention must never make it live longer — a video replicated to two thousand devices still dies on schedule, same as a post nobody saw. Dependent objects (comments, reactions, replies) are additionally capped at their parent's remaining lifetime, so a thread can't outlive the post it's attached to.

This licenses a concrete product surface: **Here**, the default feed — content actually associated with the user's current Ghost — and **Echoes**, a separate, optional surface for content that physically arrived in the current Ghost by passing through a chain of real peer encounters, not a server-side recommendation. An Echo has a genuine physical propagation history (Ghost A → someone who left → Ghost B → another peer → Ghost C → here) even when GhostNet doesn't expose the full path. This is how a concert clip can plausibly turn into something resembling digital folklore — Austin to Houston to New Orleans — without GhostNet ever running anything resembling a global algorithm: it happens because people carrying valid, unexpired copies physically moved through those networks, and it still stops the moment the copies expire.

Leaving a Ghost ends live participation in it — no more browsing its ongoing feed — but does not delete what's already cached; those objects may keep counting down toward their own expiration and remain eligible to propagate onward, exactly the way a Ghost's echoes can outlive the Ghost itself for a little while, never past their original expiry. See `docs/carry-ttl-scope-semantics.md` for the full formalization, including the GHOST_LOCAL/CARRYABLE/DIRECT scope model this implies.

## 8. Identity and relationships

Default to contextual identity — a pseudonym within a Ghost that doesn't automatically become a globally searchable permanent profile (e.g. `silver-otter-41` tonight, `neon-comet-92` next week; neither publicly linkable). Users who want continuity can mutually exchange persistent public keys via a "Remember each other" action; future Ghosts can then recognize that trusted relationship without a global follower database.

Normal social media makes relationships permanent unless you remove them. GhostNet can make relationships temporary unless you deliberately preserve them.

## 9. Feed and recommendation model

Each device independently ranks the objects it knows about, using local signals, without uploading a full behavioral history to a recommendation service. Inputs: recency, independent nearby reactions, conversation activity, physical relevance/current Ghost, locally computed trust, media availability, user-selected interests, content confirmations/contradictions. Possible feed modes: Trending Nearby, Newest, Remembered People First, Most Discussed, Random Discovery, eventually custom ranking plugins.

## 10. Example: music festival

Strong flagship use case (cellular congestion, thousands of capable devices co-located): local photo/video feed, unofficial crowd updates, requests for chargers/rides/food/meetup partners, lost-and-found, organizer-signed schedule/emergency notices, peer-confirmed crowd reports, sub-Ghosts per stage, popular videos replicating through the audience, natural dissolution when the festival ends.

## 12. Difference from Manyverse and conventional P2P social networks

Not differentiated merely by being decentralized or offline-capable — the distinction is that physical co-presence and changing crowd topology are the primary social organizing mechanism.

## 13. Proposed architecture

Separate product semantics from transport; don't reinvent every networking layer.

- GhostNet application: feed, profiles, media, comments, DMs, needs, lost-and-found.
- Social/object layer: posts, reactions, scopes, identities, signatures, TTL and moderation metadata.
- Media layer: content addressing, thumbnails, chunking, caching, deduplication, verification.
- Peer synchronization layer: reconciliation, object exchange, availability, conflict handling.
- Transport abstraction: BLE discovery/control, local Wi-Fi/peer-to-peer high-bandwidth transfer, LAN, optional relays.

BLE alone should not be assumed to carry a modern media platform; low-bandwidth discovery/control and higher-bandwidth local media transfer should be treated as separate concerns where platform APIs permit.

## 14. Core object model (illustrative)

```
Object
- id / content hash
- type: post | image | video | comment | reaction | poll | need | found | notice
- author key or ephemeral pseudonym
- created_at
- ghost / scope metadata
- payload or media manifest
- signature
- TTL / expiry
- replication hints
- reply / thread references
- moderation metadata
- optional trust / authority proof
```

## 15. Moderation and abuse

Local block/mute lists, rate limits and per-peer resource budgets, spam/duplicate suppression, sybil-resistance without mandatory global identity, user-selectable content filters, signed moderator roles for managed events, locally computed trust/reputation, report objects propagating under constrained rules, media safety controls and conservative auto-download defaults, strong controls against unsolicited high-bandwidth transfers.

## 16. Privacy model

No mandatory permanent public identity; ephemeral pseudonyms easy; private messages end-to-end encrypted; persistent recognition requires deliberate key exchange; discovery identifiers rotate where practical; minimize leakage from repeated encounters; no global behavioral profiling required for local ranking; location not automatically treated as trusted precise GPS proof.

## 17. Hard technical problems

iOS/Android background discovery and BLE/P2P restrictions; high-bandwidth local media transfer across heterogeneous devices; battery cost of continuous discovery/sync/caching; fast reconciliation when crowds split/merge; dedup and conflict resolution without a canonical database; media storage limits and fair cache eviction; sybil attacks, spam, harassment, abusive content; privacy leakage from stable identifiers or encounter patterns; authenticating official event/authority messages without centralizing the network; usefulness at low adoption density (a Ghost with two users is not a social platform).

## 18. Adoption / cold-start problem

Network-effect challenge more severe than a normal app — the defining experience depends on other nearby users. First launch strategy should target environments where many people can be onboarded together: festivals, conferences, universities, hackathons, conventions, camps, organized events. A managed event mode can coexist with the decentralized architecture: an organizer may promote the app, publish a signed event identity, and seed initial schedule/map content, while attendees still collectively carry and distribute the network once present.

## 19. Recommended MVP

1. Two-platform strategy decision (start with the platform that permits the most reliable peer networking).
2. Ephemeral local identity / pseudonym.
3. Peer discovery and a visible nearby-peer count.
4. One local Ghost with deterministic membership rules for the prototype.
5. Text posts.
6. Small images with thumbnails and peer retrieval.
7. Comments and reactions.
8. Local feed computed entirely on-device.
9. TTL / expiry.
10. Basic blocking and rate limiting.
11. Debug inspector showing peers, objects, copies, hashes, expiry, transport.

## 20. MVP demonstration

Ten phones. No internet. One social network. Devices in a room, normal internet disabled, working feed with text and images; a photo posted, nearby peers obtain it; devices split into two groups, each keeps operating; groups reunite, state reconciles; original publisher leaves, cached media remains available from other peers; a short-lived post expires and disappears.

## 21. What GhostNet is not

Not a claim that P2P/mesh social networking is new. Not merely Bitchat with a feed UI. Not a decentralized Instagram clone. Not dependent on a blockchain. Not required to preserve all content forever. Not necessarily anonymous — contextual and privacy-preserving by default. Not tied permanently to Bluetooth or any single transport.

## 22. Relationship to existing work

Builds openly on prior art: Secure Scuttlebutt/Manyverse; Bitchat, Bridgefy, FireChat; local-first software; delay-tolerant/opportunistic networking; content-addressed storage and BitTorrent-style distribution; CRDTs; proximity/community apps. The product thesis is the combination: a polished social-media experience whose temporary communities, content availability, and topology are materially shaped by physical co-presence and movement.

## 23. Open research questions before implementation

How should a Ghost be identified (explicit event key, encounter graph, local beacon, geographic hint, hybrid)? What conditions cause Ghosts to split or merge? Which content follows users across Ghost boundaries vs. staying local? How should media replication decisions be made under battery/storage constraints? Can P2P Wi-Fi behavior be made sufficiently reliable on iOS and Android? How should ephemeral identities rotate without making abuse prevention impossible? What minimum peer density produces a compelling experience? How can organizers sign authoritative notices while preserving decentralization? How should local ranking resist manipulation by many fake peers? Which existing replication protocol should be reused instead of invented?

## 24. Long-term vision

If the MVP works, GhostNet can evolve from a local feed into a complete ephemeral social platform. The crowd is the social graph. The crowd is the database. The crowd is the CDN. When the crowd disappears, the Ghost can disappear with it.

## 25. One-sentence definition

GhostNet is an open-source, infrastructureless social-media platform where temporary communities form from physical co-presence and participating devices collectively store, distribute, rank, and eventually forget the network's content.

## 26. Current recommendation

Treat GhostNet as a consumer application first and a protocol experiment second. Reuse proven networking and replication ideas wherever possible. Success is judged by whether normal users experience a useful, lively local social platform when conventional internet infrastructure is absent or undesirable.
