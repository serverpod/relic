/**
 * Adds the version picker above the desktop docs sidebar, as on
 * docs.serverpod.dev.
 */
import React from 'react';
import Content from '@theme-original/DocSidebar/Desktop/Content';
import SidebarVersionPicker from '@site/src/components/SidebarVersionPicker';

export default function ContentWrapper(props) {
  return (
    <>
      <SidebarVersionPicker />
      <Content {...props} />
    </>
  );
}
