// @ts-check
// Note: type annotations allow type checking and IDEs autocompletion

import { themes } from 'prism-react-renderer';
const lightCodeTheme = themes.github;
const darkCodeTheme = themes.dracula;

// Only the latest released version is indexed by search engines and Algolia.
// Next (unreleased) and older versions get a noindex tag and are left out of
// the sitemap.
const [, ...olderVersions] = require('./versions.json');
const noIndexVersions = Object.fromEntries(
  ['current', ...olderVersions].map((version) => [version, { noIndex: true }]),
);

/** @type {import('@docusaurus/types').Config} */
const config = {
  title: 'Relic',
  tagline: 'Strictly typed HTTP server with incredible performance.',
  url: 'https://docs.dartrelic.dev',
  baseUrl: '/',
  onBrokenLinks: 'throw',
  favicon: 'img/favicon.png',
  organizationName: 'serverpod', // Usually your GitHub org/user name.
  projectName: 'relic', // Usually your repo name.
  trailingSlash: false,
  headTags: [
    {
      tagName: 'meta',
      attributes: {
        name: 'algolia-site-verification',
        content: '1EF8A34ACEB65B30',
      },
    },
  ],
  markdown: {
    mermaid: true,
    hooks: {
      onBrokenMarkdownLinks: 'warn',
    },
  },
  themes: ['@docusaurus/theme-mermaid', 'docusaurus-theme-github-codeblock'],
  presets: [
    [
      'classic',
      /** @type {import('@docusaurus/preset-classic').Options} */
      ({
        docs: {
          routeBasePath: '/',
          sidebarPath: require.resolve('./sidebars.js'),
          // Please change this to your repo.
          editUrl: 'https://github.com/serverpod/relic/tree/main/doc/site/',
          breadcrumbs: false,
          versions: noIndexVersions,
          remarkPlugins: [
            [
              require('blended-include-code-plugin'),
              { marker: 'GITHUB_CODE_BLOCK' },
            ],
          ],
        },
        blog: false,
        theme: {
          customCss: require.resolve('./src/css/custom.css'),
        },
        gtag: {
          trackingID: 'G-0EYLJMP04H',
          anonymizeIP: true,
        },
      }),
    ],
  ],

  themeConfig:
    /** @type {import('@docusaurus/preset-classic').ThemeConfig} */
    ({
      colorMode: {
        respectPrefersColorScheme: true,
        // As on docs.serverpod.dev: follow the system theme, with no switch
        // in the menu bar.
        disableSwitch: true,
      },
      navbar: {
        logo: {
          alt: 'Serverpod Logo',
          src: 'img/logo-horizontal.svg',
          srcDark: 'img/logo-horizontal-dark.svg',
          href: 'https://serverpod.dev',
          target: '_self',
        },
        // The same menu bar as docs.serverpod.dev, so moving between the
        // Serverpod docs and the Relic docs feels like one site. The "Docs"
        // link beside the logo is added in src/theme/Navbar/Logo. Relic is
        // highlighted on every page; the other products open on
        // docs.serverpod.dev. The version picker is in the docs sidebar:
        // src/components/SidebarVersionPicker.
        items: [
          {
            href: 'https://docs.serverpod.dev/appstudio',
            label: 'App Studio',
            target: '_self',
            position: 'right',
          },
          {
            href: 'https://docs.serverpod.dev/framework',
            label: 'Serverpod Framework',
            target: '_self',
            position: 'right',
          },
          {
            href: 'https://docs.serverpod.dev/cloud',
            label: 'Serverpod Cloud',
            target: '_self',
            position: 'right',
          },
          {
            type: 'doc',
            docId: 'index',
            label: 'Relic',
            position: 'right',
          },
          {
            href: 'https://pub.dev/documentation/relic/latest/relic/',
            label: 'API reference',
            target: '_self',
            position: 'right',
          },
          {
            type: 'search',
            position: 'right',
          },
        ],
      },
      footer: {
        style: 'dark',
        copyright: `Copyright © ${new Date().getFullYear()} Serverpod authors.`,
      },
      prism: {
        theme: lightCodeTheme,
        darkTheme: darkCodeTheme,
        additionalLanguages: ['dart', 'bash'],
      },
      // Searches the index shared with docs.serverpod.dev, so readers find
      // the Relic docs and the Serverpod docs from either site. The search-only
      // `apiKey` is safe to commit.
      algolia: {
        appId: '6LZRX3JBXY',
        indexName: 'Serverpod docs',
        apiKey: '2f0125e1ff6fe9469eac332ea47423d6',
        // Contextual search would only show pages tagged with this site's
        // docs version. The index holds only the current version of each
        // product, so searching all of it shows Relic and the current
        // Serverpod docs (Framework, Cloud and App Studio).
        contextualSearch: false,
        // Results on docs.serverpod.dev open there instead of as a path on
        // this site.
        externalUrlRegex: 'docs\\.serverpod\\.dev',
      },
    }),
  plugins: [
    [
      '@docusaurus/plugin-client-redirects',
      {
        redirects: [],
      },
    ],
  ],
};

module.exports = config;
