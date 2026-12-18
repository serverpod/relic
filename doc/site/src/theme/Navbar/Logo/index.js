/**
 * Adds the "Docs" link beside the logo, as on docs.serverpod.dev. The logo
 * opens serverpod.dev; "Docs" opens the Serverpod docs landing page, which
 * lists every product, Relic included. Docusaurus renders this component in
 * the top bar and in the header of the mobile menu, so the link shows in both.
 */
import React from 'react';
import Link from '@docusaurus/Link';
import Logo from '@theme-original/Navbar/Logo';

export default function LogoWrapper(props) {
  return (
    <>
      <Logo {...props} />
      <Link href="https://docs.serverpod.dev/" target="_self" className="navbar-docs-label">
        Docs
      </Link>
    </>
  );
}
