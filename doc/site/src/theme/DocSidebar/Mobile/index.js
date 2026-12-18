/**
 * Copy of the Docusaurus 3.10 mobile docs sidebar, with the version picker
 * added above the list, as on docs.serverpod.dev. The original builds its menu in an inner
 * component, so it cannot be wrapped.
 *
 * When upgrading Docusaurus, compare this file with
 * @docusaurus/theme-classic/lib/theme/DocSidebar/Mobile/index.js and copy
 * over any changes.
 */
import React from 'react';
import clsx from 'clsx';
import {
  NavbarSecondaryMenuFiller,
  ThemeClassNames,
} from '@docusaurus/theme-common';
import {useNavbarMobileSidebar} from '@docusaurus/theme-common/internal';
import DocSidebarItems from '@theme/DocSidebarItems';
import SidebarVersionPicker from '@site/src/components/SidebarVersionPicker';

function DocSidebarMobileSecondaryMenu({sidebar, path}) {
  const mobileSidebar = useNavbarMobileSidebar();
  return (
    <>
      <SidebarVersionPicker />
      <ul className={clsx(ThemeClassNames.docs.docSidebarMenu, 'menu__list')}>
        <DocSidebarItems
          items={sidebar}
          activePath={path}
          onItemClick={(item) => {
            // Close the menu only when the click navigates somewhere.
            if (item.type === 'category' && item.href) {
              mobileSidebar.toggle();
            }
            if (item.type === 'link') {
              mobileSidebar.toggle();
            }
          }}
          level={1}
        />
      </ul>
    </>
  );
}

function DocSidebarMobile(props) {
  return (
    <NavbarSecondaryMenuFiller
      component={DocSidebarMobileSecondaryMenu}
      props={props}
    />
  );
}

export default React.memo(DocSidebarMobile);
