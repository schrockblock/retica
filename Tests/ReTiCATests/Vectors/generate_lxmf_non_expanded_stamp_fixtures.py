#!/usr/bin/env python3
# Run in the conda `rns-162` env (rns 1.6.2, lxmf 1.3.2) by absolute path, from this directory:
#   /Users/ell/opt/anaconda3/envs/rns-162/bin/python generate_lxmf_non_expanded_stamp_fixtures.py > lxmf_non_expanded_stamp_fixtures.json
#
# NON-EXPANDED workblock stamps, which LXMF 1.3.2 generates and accepts (its workblock is the raw
# material, no HKDF expansion) beside the older expanded ones. LXMF 1.3.0 refused them. Also the
# propagation node announce, which 1.3.2 refuses without an implementation name and a version in its
# metadata. Every verdict below comes from genuine reference code: RNS.Stamps.generate_stamp / stamp_valid /
# stamp_value, LXMF.LXStamper.validate_pn_stamp / validate_peering_key / stamp_workblock,
# LXMF.LXMessage.validate_stamp and LXMF.pn_announce_data_is_valid. Nothing is hand-rolled.
# Stubs: RNS.Transport.register_destination (network edge only, so Destinations can be built offline).
#
# Per kind (message id, transient id, peering id) the generator asserts the stamp is valid against the
# non-expanded workblock at the cost, and that the EXPANDED value is below the cost (it regenerates
# otherwise, so the acceptance is never an accidental expanded pass).
#
# Stamps are random, so each run emits different bytes. The committed JSON is one run.

import json
import logging

logging.disable(logging.CRITICAL)

import RNS
RNS.loglevel = -1
from RNS import Stamps
import LXMF
import LXMF.LXStamper as LXStamper
import RNS.vendor.umsgpack as msgpack
from LXMF.LXMF import PN_META_IMPL_NAME, PN_META_VERSION, pn_announce_data_is_valid

COST = 12
SIZE = LXStamper.STAMP_SIZE


def non_expanded_stamp(material, rounds):
    """A genuine reference non-expanded stamp whose EXPANDED value (over `rounds`) is below COST."""
    expanded = LXStamper.stamp_workblock(material, expand_rounds=rounds)
    while True:
        stamp, value = Stamps.generate_stamp(material, COST, no_expand=True, size=SIZE)
        assert len(stamp) == SIZE
        assert Stamps.stamp_valid(stamp, COST, material), "non-expanded stamp must meet the cost"
        expanded_value = Stamps.stamp_value(expanded, stamp)
        if expanded_value < COST:
            assert not Stamps.stamp_valid(stamp, COST, expanded)
            return stamp, value, expanded_value


# --- delivery stamp, over a real LXMessage ------------------------------------------------------------
RNS.Transport.register_destination = staticmethod(lambda *a, **k: None)
src = RNS.Destination(RNS.Identity(), RNS.Destination.IN, RNS.Destination.SINGLE, "lxmf", "delivery")
dst = RNS.Destination(RNS.Identity(), RNS.Destination.OUT, RNS.Destination.SINGLE, "lxmf", "delivery")
msg = LXMF.LXMessage(dst, src, content=b"non-expanded", title=b"stamp")
msg.timestamp = 1700000000.25
msg.defer_stamp = False
msg.pack()
assert msg.stamp is None
stamp, ne_value, expanded_value = non_expanded_stamp(msg.message_id, LXStamper.WORKBLOCK_EXPAND_ROUNDS_LEGACY)
msg.stamp = stamp
message = {
    "packed": msg.packed.hex(),
    "hash": msg.hash.hex(),
    "stamp": stamp.hex(),
    "non_expanded_value": ne_value,
    "expanded_value": expanded_value,
    "reference_validate_stamp": msg.validate_stamp(COST),
    "non_expanded_stamp_valid": Stamps.stamp_valid(stamp, COST, msg.message_id),
}
assert message["reference_validate_stamp"] is True and message["non_expanded_stamp_valid"] is True

# --- propagation-node stamp ---------------------------------------------------------------------------
# A transient: lxm_data longer than LXMF_OVERHEAD + STAMP_SIZE, so validate_pn_stamp reads it.
lxm_data = RNS.Identity.full_hash(b"retica-non-expanded-pn") * 5
transient_id = RNS.Identity.full_hash(lxm_data)
pn_stamp, pn_ne_value, pn_expanded_value = non_expanded_stamp(transient_id, LXStamper.WORKBLOCK_EXPAND_ROUNDS_PN_LEGACY)
pn_result = LXStamper.validate_pn_stamp(lxm_data + pn_stamp, COST)
assert pn_result == (transient_id, lxm_data, pn_ne_value, pn_stamp)
pn = {
    "lxm_data": lxm_data.hex(),
    "transient_id": transient_id.hex(),
    "stamp": pn_stamp.hex(),
    "non_expanded_value": pn_ne_value,
    "expanded_value": pn_expanded_value,
    "reference_validate_pn_stamp_accepts": pn_result[0] is not None,
    "non_expanded_stamp_valid": Stamps.stamp_valid(pn_stamp, COST, transient_id),
}
assert pn["non_expanded_stamp_valid"] is True

# --- peering key --------------------------------------------------------------------------------------
peering_id = RNS.Identity.full_hash(b"retica-non-expanded-peering")
pk_stamp, pk_ne_value, pk_expanded_value = non_expanded_stamp(peering_id, LXStamper.WORKBLOCK_EXPAND_ROUNDS_PEERING_LEGACY)
peering = {
    "peering_id": peering_id.hex(),
    "stamp": pk_stamp.hex(),
    "non_expanded_value": pk_ne_value,
    "expanded_value": pk_expanded_value,
    "reference_validate_peering_key": LXStamper.validate_peering_key(peering_id, pk_stamp, COST),
    "non_expanded_stamp_valid": Stamps.stamp_valid(pk_stamp, COST, peering_id),
}
assert peering["reference_validate_peering_key"] is True and peering["non_expanded_stamp_valid"] is True

# --- propagation node announce ------------------------------------------------------------------------
def pn_announce(metadata):
    data = msgpack.packb([False, 1700000000, True, 256, 10240, [16, 3, 18], metadata, [16.0, 3.0, 18.0]])
    return {"app_data": data.hex(), "reference_valid": pn_announce_data_is_valid(data)}


named = pn_announce({PN_META_IMPL_NAME: "ReTiCA", PN_META_VERSION: "1.0"})
unnamed = pn_announce({})
assert named["reference_valid"] is True and unnamed["reference_valid"] is False

print(json.dumps({
    "versions": {"rns": RNS.__version__, "lxmf": LXMF.__version__},
    "cost": COST,
    "message": message,
    "pn": pn,
    "peering": peering,
    "announce_with_metadata": named,
    "announce_without_metadata": unnamed,
}, indent=2))
