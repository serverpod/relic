import React, {useEffect, useId, useRef, useState} from 'react';
import clsx from 'clsx';
import Link from '@docusaurus/Link';
import {useLocation} from '@docusaurus/router';
import {
  useActiveDocContext,
  useActivePlugin,
  useDocsPreferredVersion,
  useVersions,
} from '@docusaurus/plugin-content-docs/client';
import {useNavbarMobileSidebar} from '@docusaurus/theme-common/internal';
import styles from './styles.module.css';

// Copied from serverpod/serverpod_docs (src/components/SidebarVersionPicker),
// so both docs sites pick versions the same way. Keep the two in step.
//
// The Relic docs are a single docs plugin, the default one.
const VERSIONED_PLUGIN_ID = 'default';

// Links to the page the reader is on in another version, keeping the query
// and heading anchor. When the page does not exist there, links to that
// version's first page.
function versionLink(version, alternateDocVersions, querySuffix) {
  const sameDoc = alternateDocVersions[version.name];
  if (sameDoc) {
    return `${sameDoc.path}${querySuffix}`;
  }
  return version.docs.find((doc) => doc.id === version.mainDocId).path;
}

function LatestBadge() {
  return <span className={styles.latest}>Latest</span>;
}

function Picker() {
  const versions = useVersions(VERSIONED_PLUGIN_ID);
  const {activeVersion, alternateDocVersions} =
    useActiveDocContext(VERSIONED_PLUGIN_ID);
  const {savePreferredVersionName} =
    useDocsPreferredVersion(VERSIONED_PLUGIN_ID);
  const {search, hash} = useLocation();
  const mobileSidebar = useNavbarMobileSidebar();
  const [open, setOpen] = useState(false);
  const rootRef = useRef(null);
  const buttonRef = useRef(null);
  const menuId = useId();

  useEffect(() => {
    if (!open) {
      return undefined;
    }
    const onPointerDown = (event) => {
      if (!rootRef.current?.contains(event.target)) {
        setOpen(false);
      }
    };
    const onKeyDown = (event) => {
      if (event.key === 'Escape') {
        setOpen(false);
        buttonRef.current?.focus();
      }
    };
    document.addEventListener('pointerdown', onPointerDown);
    document.addEventListener('keydown', onKeyDown);
    return () => {
      document.removeEventListener('pointerdown', onPointerDown);
      document.removeEventListener('keydown', onKeyDown);
    };
  }, [open]);

  if (!activeVersion || versions.length <= 1) {
    return null;
  }

  return (
    <div
      ref={rootRef}
      className={styles.picker}
      onBlur={(event) => {
        // Close when keyboard focus moves out of the picker.
        if (!event.currentTarget.contains(event.relatedTarget)) {
          setOpen(false);
        }
      }}>
      <button
        ref={buttonRef}
        type="button"
        className={styles.button}
        aria-expanded={open}
        aria-controls={menuId}
        aria-label={`Version ${activeVersion.label}${activeVersion.isLast ? ', latest' : ''}`}
        onClick={() => setOpen((isOpen) => !isOpen)}>
        <span className={styles.current}>{activeVersion.label}</span>
        {activeVersion.isLast && <LatestBadge />}
        <svg
          className={clsx(styles.chevron, open && styles.chevronOpen)}
          aria-hidden="true"
          width="16"
          height="16"
          viewBox="0 0 24 24"
          fill="none"
          stroke="currentColor"
          strokeWidth="2"
          strokeLinecap="round"
          strokeLinejoin="round">
          <path d="m6 9 6 6 6-6" />
        </svg>
      </button>
      <ul
        id={menuId}
        className={styles.menu}
        aria-label="Versions"
        hidden={!open}>
        {versions.map((version) => {
          const isActive = version.name === activeVersion.name;
          return (
            <li key={version.name}>
              <Link
                to={versionLink(version, alternateDocVersions, search + hash)}
                className={clsx(styles.item, isActive && styles.itemActive)}
                aria-current={isActive ? 'page' : undefined}
                onClick={() => {
                  savePreferredVersionName(version.name);
                  setOpen(false);
                  if (mobileSidebar.shown) {
                    mobileSidebar.toggle();
                  }
                }}>
                {version.label}
                {version.isLast && <LatestBadge />}
              </Link>
            </li>
          );
        })}
      </ul>
    </div>
  );
}

/** Version picker shown above the docs sidebar. */
export default function SidebarVersionPicker() {
  const activePlugin = useActivePlugin();
  if (activePlugin?.pluginId !== VERSIONED_PLUGIN_ID) {
    return null;
  }
  return <Picker />;
}
