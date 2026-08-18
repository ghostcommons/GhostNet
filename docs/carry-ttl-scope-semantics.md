# GhostNet Carry, TTL, and Cross-Ghost Propagation Semantics

This formalizes how storage, propagation, and visibility relate to each other, why TTL must be absolute and never reset by replication, and how content can cross Ghost boundaries (the "Here and Echoes" product model) without turning GhostNet into a conventional global feed. It's the reference for Milestone 3's TTL rules, the Ghost-membership milestone's leave/visibility semantics, and the eventual GHOST_LOCAL/CARRYABLE/DIRECT scope types once relay exists. See `docs/GhostNet_Concept.md` §7.6 for the condensed, product-level version of the Here/Echoes idea — this document is the full formalization it points back to.

## Purpose

GhostNet must distinguish between three separate concepts:

1. **Storage** — whether an object is physically cached on a device.
2. **Propagation** — whether that device is allowed to transmit the object to another peer.
3. **Visibility** — whether that object is eligible to appear in the current Ghost's feed.

These are intentionally independent.

A user leaving a Ghost does not automatically delete every GhostNet object cached on their device. Their device may continue carrying valid objects and propagate them through later peer encounters. However, leaving a Ghost ends the user's live participation in that Ghost.

## Core rule: leaving a Ghost is not the same as object expiry

Example — Ghost A ("Concert"), a user's device currently caches:

```
Post A
Photo B
Video C
Post D
```

The user leaves Ghost A. Their device may still contain:

```
CACHE
Post A   expires in 3h
Photo B  expires in 20h
Video C  expires in 2d
Post D   expires in 6d
```

These cached objects may remain available for propagation until their original expiration time. However, the user must no longer be able to continue browsing the live Concert Ghost after leaving it.

| | |
|---|---|
| Live access to Ghost A | NO |
| Cached Ghost A objects | POSSIBLY YES |
| Ability to propagate eligible objects | POSSIBLY YES |

## TTL is absolute and never resets

Every expiring GhostNet object must contain an immutable original creation time and expiration time:

```
Object {
    created_at
    expires_at
    ...
}
```

For a normal object: `expires_at = created_at + original_ttl`. **Replication must never reset or extend this TTL.**

```
Original object
48h remaining
    ↓ replicated
Peer A
31h remaining
    ↓ replicated
Peer B
17h remaining
    ↓ replicated
Peer C
4h remaining
    ↓
0h remaining
EXPIRED
```

Once `expires_at` has passed:
- the object is invalid for normal GhostNet propagation;
- compliant clients must not advertise or forward it;
- it should no longer appear in feeds;
- cached copies become eligible for garbage collection.

Popularity, reactions, comments, repost-like behavior, replication count, or movement between Ghosts must never extend the original expiration time.

**Core principle: attention may make an object travel farther, but attention must never make it live longer.**

## Child objects must not outlive their parent

Comments, replies, reactions, and other dependent social objects should not remain valid after the object they reference expires:

```
child.expires_at = min(child_requested_expiry, parent.expires_at)
```

```
POST
├── COMMENT
│   ├── REPLY
│   └── REACTION
├── COMMENT
└── REACTION
        ↓ parent expiry
All dependent social objects become invalid.
```

This prevents orphaned comments or reactions from surviving after the original social context disappears.

## Object scope must be separate from TTL

TTL answers *how long may this object exist?* Scope answers *where and how may this object propagate or appear?*

Initial scope concepts should include at least:

### GHOST_LOCAL

The object belongs only to its origin Ghost and should not intentionally propagate into unrelated Ghosts.

> "Anyone have a USB-C charger?"

This request is useful only in the current physical community. Leaving the Ghost should normally end its useful propagation.

### CARRYABLE

The object may remain cached on devices after they leave its origin Ghost and may propagate through future peer encounters until expiration.

> A 15-second concert video — a user may leave the concert while still carrying this object. Their device may later encounter other GhostNet peers and relay it.

### DIRECT

Reserved for encrypted objects intended for particular recipients or identities. Intermediate devices may carry such objects without being able to read them. This can support future delay-tolerant direct messaging or mailbox behavior.

## Carrying content does not automatically make it visible

A device may cache and propagate an object without showing that object in its current Ghost's main feed:

```
Video C
cached locally:        YES
allowed to propagate:  YES
visible in Ghost B:    NO
```

This distinction is critical. Otherwise every Ghost would eventually fill with unrelated content carried in from elsewhere, effectively recreating a global feed.

## Cross-Ghost propagation

```
Ghost A — Concert
        │
        │ user leaves carrying Video C
        ▼
Ghost B — Train
```

The device may continue carrying Video C. It may transmit Video C to peers in Ghost B if the object's propagation policy permits. However, Video C should not automatically appear in Ghost B's main local feed.

**GhostNet must distinguish: transport availability ≠ feed eligibility.**

## Proposed product model: Here and Echoes

A promising way to expose cross-Ghost propagation without destroying GhostNet's local philosophy is to separate local social content from carried content.

### Here 👻

The primary GhostNet experience. Contains content associated with the user's current Ghost: posts created here, photos/videos created here, current conversations, local needs/offers, local polls, lost-and-found, relevant event information. This should remain the default feed.

### Echoes 🌊

A separate optional surface for content physically carried into the current Ghost by people who are actually present. Echoes are not fetched from a global server and are not algorithmically selected from the internet. An Echo appears because a chain of physical peer encounters brought that content to somebody currently participating in this Ghost:

```
Ghost A
  ↓
person physically leaves
  ↓
Ghost B
  ↓
another peer receives object
  ↓
Ghost C
  ↓
object eventually reaches current Ghost
```

Every Echo has a physical propagation history, even if GhostNet does not expose the complete path to users.

### Why Echoes matter

Echoes allow GhostNet content to travel beyond its birthplace without turning GhostNet into a conventional global social network.

Normal social media: `Creator → central server → global recommendation algorithm → millions of unrelated users`.

GhostNet Echo: `Creator → nearby peers → human movement → new encounters → more peers → another Ghost`.

Content spreads because people physically carry it through society. This can create something resembling digital folklore — an interesting video might propagate Austin → Round Rock → San Antonio → Houston → New Orleans, not because GhostNet promoted it nationally, but because enough people carrying valid copies physically moved through those networks.

## Virality and replication

Popular objects may become more available because more people request and cache them:

```
boring post          popular video
1 copy                1
  ↓                   ↓
2 copies              8
  ↓                   ↓
0                     50
                      ↓
                      300
                      ↓
                      2,000
```

This is allowed. **What is not allowed is extending the object's lifetime.** Even an object replicated to thousands of peers must die when its signed expiration time arrives:

```
2,000 valid copies
       ↓ expires_at reached
2,000 invalid copies
       ↓ garbage collection
0 network-valid copies
```

## Ghost disappearance versus Echo persistence

When a Ghost dies, that does not necessarily mean every object originating from it instantly vanishes from every device:

| | |
|---|---|
| Origin Ghost | DEAD |
| Some valid carried objects | MAY STILL EXIST |
| Original TTL | CONTINUES COUNTING DOWN |

Those objects may continue traveling according to their scope until expiration. **Ghosts disappear, but their echoes may survive for a limited time.**

The Ghost itself represents a temporary physical social environment. Objects created within it may temporarily outlive that environment if their propagation policy allows them to travel. They can never outlive their original expiration.

## User access rule

A user leaving a Ghost should lose access to that Ghost's continuing live feed.

| | |
|---|---|
| Concert Ghost still active | YES |
| User physically left | YES |
| Can user sit at home and refresh Concert Ghost? | NO |

The user's device may still carry cached Concert objects internally, but this must not be interpreted as continued membership. This distinction protects GhostNet's finite, place-dependent social model.

## Personal saving is outside GhostNet propagation

Users may deliberately save content they care about ("Save to device"). A saved photo/video or snapshot may remain indefinitely in the user's personal storage — that does not keep the live GhostNet object alive:

| | |
|---|---|
| GhostNet network object | expired / gone |
| User's personal saved copy | still exists |

GhostNet cannot prevent screenshots, screen recordings, exported files, or modified clients from preserving data. The protocol guarantee is therefore about what compliant GhostNet clients continue treating as valid network objects.

## TTL direction

Do not hard-code the final TTL policy prematurely. The important invariant is:

```
created_at
+
immutable expires_at
+
no renewal
+
no replication reset
```

Different object classes may have different default lifetimes. Possible examples:

| Object class | Suggested range |
|---|---|
| Need / offer | 30–60 minutes |
| Poll | 2–12 hours |
| Local informational post | 12–24 hours |
| Normal social post | 24–72 hours |
| Photo / video | 1–7 days |
| Lost-and-found | 1–7 days |

The protocol may eventually use something like:

```
STANDARD_SOCIAL_MAX_TTL = 7 days
ABSOLUTE_PROTOCOL_MAX_TTL = 30 days
```

However, this remains a product decision and should not be treated as finalized until real-world propagation behavior is tested. The key insight is that a longer TTL does not necessarily mean conventional persistence — for carryable objects, TTL also controls how much time and physical distance an object has available to propagate through human encounters.

## Required implementation principle

Do not model an object simply as `is_visible = is_stored` or `is_propagatable = is_visible`. Instead evaluate these independently:

```
stored(object, device)
propagation_allowed(object, current_context, peer)
visible_in_feed(object, current_ghost, user_context)
expired(object, now)
```

A valid object can therefore occupy states such as `stored = true, propagatable = true, visible = false, expired = false`. This state is expected and useful.

## Product principle

The resulting model should preserve all three GhostNet goals simultaneously:

- **Locality** — the primary social experience is determined by the physical Ghost the user currently occupies.
- **Movement** — people can physically carry valid information between otherwise disconnected communities.
- **Finiteness** — every public GhostNet social object eventually expires regardless of its popularity.

Ghosts are temporary places. People carry echoes between them. Popularity determines how far an object travels, not how long it lives.
