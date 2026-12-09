import Logo from "../Logo";
import NavItem from "./NavItem";
import { Link } from "react-router-dom";
import GeneralSettings from "../menu/GeneralSettings";
import AccountSettings from "../menu/AccountSettings";
import useNavigation from "@/hooks/use-navigation";

function Sidebar() {
  const navbarLinks = useNavigation();

  return (
    <aside className="scrollbar-container scrollbar-hidden absolute inset-y-0 left-0 z-10 flex w-[232px] flex-col justify-between overflow-y-auto border-r border-border bg-card px-3 py-4">
      <span tabIndex={0} className="sr-only" />
      <div className="flex w-full flex-col gap-1">
        <Link to="/" className="mb-4 flex items-center px-3">
          {/* mindZen wordmark replaces the old icon + "Frigate" text */}
          <Logo className="h-12 w-auto" />
        </Link>
        {navbarLinks.map((item) => (
          <NavItem key={item.id} item={item} Icon={item.icon} showLabel />
        ))}
      </div>
      <div className="mb-8 flex flex-col gap-1">
        <GeneralSettings showLabel />
        <AccountSettings showLabel />
      </div>
    </aside>
  );
}

export default Sidebar;
