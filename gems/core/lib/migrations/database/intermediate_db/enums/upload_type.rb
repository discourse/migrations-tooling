# frozen_string_literal: true

# This file is auto-generated from the IntermediateDB schema. To make changes,
# update the configuration files in "gems/tooling/config/schema/" and then run
# `bin/disco schema generate` to regenerate this file.

module Migrations
  module Database
    module IntermediateDB
      module Enums
        module UploadType
          extend Migrations::Enum

          AVATAR = "avatar"
          CARD_BACKGROUND = "card_background"
          CUSTOM_EMOJI = "custom_emoji"
          PROFILE_BACKGROUND = "profile_background"
        end
      end
    end
  end
end
