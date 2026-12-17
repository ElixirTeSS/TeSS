module InSpace
  extend ActiveSupport::Concern

  included do
    belongs_to :space, optional: true

    if TeSS::Config.solr_enabled
      searchable do
        integer :space_id
      end
    end
  end

  def space= s
    return if s.global?
    return super(nil) if s.default?
    super
  end

  class_methods do
    def in_current_space
      Space.current_space&.global? ? in_public_spaces : where(space_id: Space.current_space&.id)
    end

    def in_public_spaces
      left_joins(:space).where(spaces: { is_private: [false, nil] })
    end

    def in_private_spaces
      joins(:space).where(spaces: { is_private: true })
    end
  end
end
