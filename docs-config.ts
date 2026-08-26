import { DocsConfig } from "./src/docs-config-types";

export default {
  siteUrl: "https://prometheus.io",

  announcement: {
    text: "Join [PromCon EU 2026](https://promcon.io/2026-munich/), the Prometheus users conference, on October 7–8, 2026 in Munich.",
    mobileText: "[PromCon EU 2026](https://promcon.io/2026-munich/) — Oct 7–8, Munich.",
    startDate: "2026-07-17",
    endDate: "2026-10-08",
  },

  kapa: {
    websiteId: "3a0017cf-dd4b-4884-96fb-1bbe1b621d1e",
    projectName: "Prometheus",
    projectColor: "#D86444",
    projectLogoPath: "/assets/prometheus-logo.svg",
    mcpServerUrl: "https://prometheus.mcp.kapa.ai",
  },

  // Docs to load from repo-local files.
  localMarkdownSources: [
    {
      docsDir: "docs",
      slugPrefix: "",
    },
  ],

  // Sources for docs to load from external repos (Prometheus, Alertmanager).
  githubMarkdownSources: [
    {
      owner: "prometheus",
      repo: "prometheus",
      repoDocsDir: "docs",
      slugPrefix: "prometheus",
      versioning: "release-branches",
      minNumVersions: 10,
    },
    {
      owner: "prometheus",
      repo: "alertmanager",
      repoDocsDir: "docs",
      slugPrefix: "alerting",
      versioning: "release-branches",
      minNumVersions: 8,
    },
    {
      owner: "prometheus-community",
      repo: "postgres_exporter",
      repoDocsDir: "docs",
      slugPrefix: "exporters/official-exporters/postgres",
      navTitle: "Postgres",
      versioning: "git-ref",
      ref: "3d2ee4adba4ec98106b6ec45e59b12f5b49ef3a4",
      allowMissingFrontmatter: true,
    },
  ],

  // Single pages to fetch from external repos (not versioned).
  githubSinglePageSources: [
    {
      owner: "prometheus",
      repo: "governance",
      branch: "main",
      filePath: "GOVERNANCE.md",
      outputPath: "governance/GOVERNANCE.md",
    },
  ],

  // All long-term support versions and their inclusive end-of-support dates.
  ltsVersions: {
    prometheus: [
      { version: "2.37", releaseDate: "2022-07-14", endDate: "2023-07-31" },
      { version: "2.45", releaseDate: "2023-06-23", endDate: "2024-07-31" },
      { version: "2.53", releaseDate: "2024-06-16", endDate: "2025-07-31" },
      { version: "3.5", releaseDate: "2025-07-14", endDate: "2026-07-31" },
      { version: "3.13", releaseDate: "2026-07-01", endDate: "2027-07-31" },
      { version: "TBD", releaseDate: "2027-06", endDate: "2028-07-31" },
    ],
  },

  // Repositories for the downloads page. The order in this file is the
  // order in which the repos are displayed on the downloads page.
  downloads: {
    owner: "prometheus",
    repos: [
      "prometheus",
      "alertmanager",
      "blackbox_exporter",
      "consul_exporter",
      "graphite_exporter",
      "memcached_exporter",
      "mysqld_exporter",
      "node_exporter",
      "promlens",
      "pushgateway",
      "statsd_exporter",
    ],
  },
} satisfies DocsConfig;
