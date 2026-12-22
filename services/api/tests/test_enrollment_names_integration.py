"""Real-PostgreSQL proof that a join key never takes another server's name.

The certificate a node gets covers the names it gives, and names are the same
in any case: a key holder asking for another server's in capitals must be
refused like one asking for it as it is written.
"""

import asyncio
import os
from uuid import uuid4

import pytest
from cryptography import x509
from cryptography.hazmat.primitives import serialization

from nebula_api.db.engine import create_database_engine, create_session_factory
from nebula_api.enrollment.service import EnrolledNode, EnrollmentRejected, EnrollmentService
from nebula_api.pki import (
    CertificateAuthority,
    create_certificate_authority,
    create_certificate_request,
)


@pytest.mark.skipif(
    not os.environ.get("NEBULA_DATABASE_URL"), reason="PostgreSQL is not configured"
)
def test_a_name_is_taken_in_any_case_and_a_label_only_once() -> None:
    engine = create_database_engine(os.environ["NEBULA_DATABASE_URL"])
    service = EnrollmentService(create_session_factory(engine), {1: b"k" * 32}, 1)
    certificate, key = create_certificate_authority(deployment_name="names")
    authority = CertificateAuthority(
        certificate=x509.load_pem_x509_certificate(certificate),
        private_key=serialization.load_pem_private_key(key, password=None),  # type: ignore[arg-type]
    )
    unique = uuid4().hex[:10]

    async def token(label: str) -> str:
        return (await service.mint(label=label)).token

    async def join(key_: str, public_host: str, agent_host: str) -> EnrolledNode:
        return await service.redeem(
            token=key_,
            csr_pem=create_certificate_request(common_name="any")[0],
            authority=authority,
            public_host=public_host,
            agent_host=agent_host,
            agent_port=9443,
        )

    async def scenario() -> None:
        first, again = await token(f"a-{unique}"), await token(f"a-{unique}")
        await join(first, f"One.{unique}.example.org", f"A.{unique}.internal")
        assert await service.name_taken(f"one.{unique}.example.org", except_server=None)
        assert await service.name_taken(f"ONE.{unique}.EXAMPLE.org", except_server=None)

        other = await token(f"b-{unique}")
        for public_host, agent_host in (
            (f"ONE.{unique}.example.org", f"b.{unique}.internal"),
            (f"b.{unique}.example.org", f"one.{unique}.EXAMPLE.org"),
            (f"b.{unique}.example.org", f"a.{unique}.INTERNAL"),
            # An address this deployment does not take, refused like the rest.
            (f"b.{unique}.example.org", "2001:db8::1"),
        ):
            with pytest.raises(EnrollmentRejected):
                await join(other, public_host, agent_host)
        # A second key made for the same new server, after the first was used.
        with pytest.raises(EnrollmentRejected):
            await join(again, f"c.{unique}.example.org", f"c.{unique}.internal")

        # Refusals leave the key usable, and the names are kept in one spelling.
        joined = await join(other, f"B.{unique}.example.org", f"b.{unique}.internal")
        names = (
            x509.load_pem_x509_certificate(joined.certificate_pem.encode())
            .extensions.get_extension_for_class(x509.SubjectAlternativeName)
            .value.get_values_for_type(x509.DNSName)
        )
        assert names == [f"b.{unique}.example.org", f"b.{unique}.internal"]

    async def run() -> None:
        try:
            await scenario()
        finally:
            await engine.dispose()

    asyncio.run(run())
