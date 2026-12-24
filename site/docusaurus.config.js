// SPDX-License-Identifier: GPL-3.0-or-later
import { themes as prismThemes } from 'prism-react-renderer';

const github = 'https://github.com/everettjf/carryseed';

export default {
  title: 'Carryseed',
  tagline: 'Run the user space of an unmodified iOS on an Apple Silicon Mac. No CPU emulation.',
  favicon: 'favicon.svg',
  url: 'https://carryseed.com',
  baseUrl: '/',
  trailingSlash: true,
  onBrokenLinks: 'throw',
  onBrokenAnchors: 'warn',
  // The documents are plain Markdown written for GitHub, not MDX.
  markdown: { format: 'detect', hooks: { onBrokenMarkdownLinks: 'throw' } },
  i18n: { defaultLocale: 'en', locales: ['en'] },
  // llms.txt, llms-full.txt and a .md beside every page, for language models (plugins/llms.mjs).
  plugins: [['./plugins/llms.mjs', { intro: 'llms-intro.md' }]],
  presets: [
    [
      'classic',
      {
        docs: { sidebarPath: './sidebars.js', exclude: ['**/README.md'] },
        blog: {
          showReadingTime: true,
          blogSidebarTitle: 'All posts',
          blogSidebarCount: 'ALL',
          feedOptions: { type: ['rss', 'atom'], xslt: true },
          onInlineAuthors: 'ignore',
          onUntruncatedBlogPosts: 'ignore',
        },
        theme: { customCss: './src/css/custom.css' },
      },
    ],
  ],
  themeConfig: {
    colorMode: { respectPrefersColorScheme: true },
    metadata: [{ name: 'description', content: 'Run unmodified iOS user space on an Apple Silicon Mac without CPU emulation.' }],
    navbar: {
      title: 'Carryseed',
      logo: { alt: '', src: 'favicon.svg' },
      items: [
        { type: 'docSidebar', sidebarId: 'docs', position: 'left', label: 'Docs' },
        { to: '/blog/', label: 'Blog', position: 'left' },
        { href: 'https://mtweak.dev/', label: 'Modern Tweaks', position: 'left' },
        { href: `${github}/releases/latest`, label: 'Download', position: 'right' },
        { href: github, label: 'GitHub', position: 'right' },
      ],
    },
    footer: {
      style: 'dark',
      links: [
        {
          title: 'Docs',
          items: [
            { label: 'User guide', to: '/docs/' },
            { label: 'Known issues', to: '/docs/known-issues/' },
            { label: 'Build Carryseed', to: '/docs/build/' },
          ],
        },
        {
          title: 'Community',
          items: [
            { label: 'Telegram', href: 'https://t.me/carryseed' },
            { label: 'Discord', href: 'https://discord.gg/qBrwsf8aF3' },
            { label: 'Issues', href: `${github}/issues` },
          ],
        },
        {
          title: 'More',
          items: [
            { label: 'Blog', to: '/blog/' },
            { label: 'GitHub', href: github },
            { label: 'Modern Tweaks', href: 'https://mtweak.dev/' },
            { label: 'iDroid, where it comes from', href: 'https://github.com/tiann/iDroid' },
            { label: 'llms.txt (for AI agents)', href: 'https://carryseed.com/llms.txt' },
          ],
        },
      ],
      copyright:
        'Carryseed is free software under the GNU GPL, version 3 or later. It is not affiliated with or endorsed by Apple, Google or the iDroid project. iOS, iPhone and Mac are trademarks of Apple Inc.',
    },
    prism: { theme: prismThemes.github, darkTheme: prismThemes.dracula, additionalLanguages: ['bash'] },
  },
};
